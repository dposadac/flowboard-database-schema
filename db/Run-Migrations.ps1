#Requires -Version 7.0

<#
.SYNOPSIS
    Aplica los scripts SQL del proyecto contra Postgres, en orden y de forma idempotente.

.DESCRIPTION
    Si la base de datos destino no existe, se conecta a la base de mantenimiento del
    servidor, ejecuta los scripts de la carpeta de aprovisionamiento (bootstrapFolder) para
    crearla, y continua con el resto de la ejecucion.

    Luego recorre las carpetas declaradas en migrations.config.json, en el orden en que
    estan declaradas, y dentro de cada una aplica los archivos .sql en orden ascendente de
    su prefijo numerico.

    Mantiene su propia tabla de control (schema_migrations) para no repetir trabajo entre
    ejecuciones, y guarda una huella del contenido de cada script aplicado para detectar
    si alguno fue editado despues de aplicarse.

    Las carpetas de scripts son de SOLO LECTURA: este runner nunca crea, edita, mueve ni
    renumera ningun archivo .sql.

.PARAMETER ConfigPath
    Ruta al archivo de configuracion. Por defecto, migrations.config.json junto a este script.

.PARAMETER ScriptsRoot
    Raiz contra la que se resuelven las carpetas declaradas en la configuracion.
    Por defecto, la carpeta padre de este script (la raiz del repositorio).

.PARAMETER WhatIf
    Muestra que scripts se aplicarian y en que orden, sin ejecutar ninguno ni escribir
    en la tabla de control.

.EXAMPLE
    pwsh -File db/Run-Migrations.ps1

.EXAMPLE
    pwsh -File db/Run-Migrations.ps1 -WhatIf

.NOTES
    Requiere PowerShell 7+ y el cliente psql (PostgreSQL 9.6 o superior, por el uso de
    multiples opciones -c/-f en una misma invocacion).

    El cliente psql puede provenir de dos lugares:

      - MODO DOCKER: si PSQL_DOCKER_CONTAINER esta definida, el runner invoca el psql que
        ya vive dentro de ese contenedor mediante 'docker exec'. No hace falta instalar
        ningun cliente en Windows. Es el modo pensado para un Postgres en Docker.

      - MODO LOCAL: si PSQL_DOCKER_CONTAINER no esta definida, se usa el psql del PATH o
        el indicado por PSQL_PATH.

    Los datos de conexion se leen EXCLUSIVAMENTE de variables de entorno. Este script no
    contiene ninguna credencial.

      Modo local:  PGHOST, PGPORT, PGDATABASE, PGUSER, PGPASSWORD
      Modo docker: PGDATABASE, PGUSER, PGPASSWORD

    En modo docker, PGHOST y PGPORT no se usan: psql corre DENTRO del contenedor de
    Postgres y se conecta por el socket local del propio servidor. El puerto publicado
    hacia el host es irrelevante ahi.

    Opcionales en ambos modos: PGMAINTENANCEDB (base de mantenimiento para el
    aprovisionamiento, 'postgres' por defecto).

    Codigos de salida:
      0 = exito total
      1 = algun script fallo, o la validacion previa fallo
      2 = no se pudo conectar a la base de datos
      3 = falta una variable de entorno requerida
      4 = cliente psql no disponible
#>

[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter()]
    [string] $ConfigPath,

    [Parameter()]
    [string] $ScriptsRoot
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Los scripts .sql se envian a psql por la entrada estandar. Sin fijar esta codificacion,
# PowerShell usaria la del sistema al canalizar hacia un proceso nativo y corromperia
# cualquier caracter no ASCII del SQL.
$OutputEncoding = [System.Text.UTF8Encoding]::new($false)

# --- Codigos de salida (contrato estable, ver contracts/run-migrations-cli.md) ---
$script:ExitSuccess           = 0
$script:ExitScriptFailure     = 1
$script:ExitConnectionFailure = 2
$script:ExitMissingEnvVar     = 3
$script:ExitPsqlNotFound      = 4

# Variables de entorno sin las cuales el runner no puede operar, segun el modo.
# En modo docker, psql corre DENTRO del contenedor de Postgres y se conecta por el socket
# local del servidor, asi que PGHOST y PGPORT no aplican: el puerto publicado hacia el host
# es irrelevante desde adentro.
$script:RequiredEnvironmentVariablesByMode = @{
    Local  = @('PGHOST', 'PGPORT', 'PGDATABASE', 'PGUSER', 'PGPASSWORD')
    Docker = @('PGDATABASE', 'PGUSER', 'PGPASSWORD')
}

# Longitud maxima del identificador en la tabla de control (script_name VARCHAR(255)).
$script:MaxScriptNameLength = 255

# Base a la que conectarse para poder crear la base destino, cuando esta no existe.
# Se puede sobrescribir con la variable de entorno PGMAINTENANCEDB.
$script:DefaultMaintenanceDatabase = 'postgres'


#region Salida en consola

function Write-RunnerMessage {
    <#
    .SYNOPSIS
        Punto unico de salida en consola. Los mensajes van en espanol.
    .DESCRIPTION
        El nivel Error escribe en stderr; los demas en stdout. Nunca imprime el valor
        de PGPASSWORD ni de ninguna credencial.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Message,

        [Parameter()]
        [ValidateSet('Info', 'Success', 'Skip', 'Error')]
        [string] $Level = 'Info'
    )

    switch ($Level) {
        'Error' {
            # Se usa el escritor de stderr directamente en lugar de Write-Error para que
            # el mensaje operativo salga limpio, sin la decoracion de un ErrorRecord.
            [Console]::Error.WriteLine($Message)
        }
        'Success' { Write-Host $Message -ForegroundColor Green }
        'Skip'    { Write-Host $Message -ForegroundColor DarkGray }
        default   { Write-Host $Message }
    }
}

#endregion


#region Configuracion y entorno

function Get-RunnerConfiguration {
    <#
    .SYNOPSIS
        Lee y valida migrations.config.json.
    .OUTPUTS
        PSCustomObject con ScriptFolders (array ordenado) y MigrationsTable.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [string] $ConfigPath,

        [Parameter(Mandatory)]
        [string] $ScriptsRoot
    )

    if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
        throw "No se encontro el archivo de configuracion: $ConfigPath"
    }

    $rawContent = Get-Content -LiteralPath $ConfigPath -Raw
    try {
        $config = $rawContent | ConvertFrom-Json
    }
    catch {
        throw "El archivo de configuracion no es JSON valido: $ConfigPath. Detalle: $($_.Exception.Message)"
    }

    $propertyNames = @($config.PSObject.Properties.Name)

    if ($propertyNames -notcontains 'scriptFolders') {
        throw "La configuracion no declara 'scriptFolders'. Es obligatorio."
    }
    if ($propertyNames -notcontains 'migrationsTable') {
        throw "La configuracion no declara 'migrationsTable'. Es obligatorio."
    }

    $declaredFolders = @($config.scriptFolders)
    if ($declaredFolders.Count -eq 0) {
        throw "'scriptFolders' esta vacio. Sin carpetas declaradas no hay nada que ejecutar."
    }

    $tableName = [string]$config.migrationsTable
    # El nombre de la tabla se interpola como IDENTIFICADOR SQL, no como literal, asi que
    # no puede pasarse por una variable de psql. Esta validacion es la defensa contra
    # inyeccion desde el archivo de configuracion.
    if ($tableName -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') {
        throw "El nombre de tabla '$tableName' no es un identificador SQL valido. Solo se admiten letras, digitos y guion bajo, comenzando por letra o guion bajo."
    }

    $scriptFolders = [System.Collections.Generic.List[pscustomobject]]::new()
    $order = 0

    foreach ($declaredFolder in $declaredFolders) {
        $folderName = ([string]$declaredFolder).Replace('\', '/').Trim('/')

        if ([string]::IsNullOrWhiteSpace($folderName)) {
            throw "'scriptFolders' contiene una entrada vacia en la posicion $order."
        }

        $folderFullPath = Join-Path -Path $ScriptsRoot -ChildPath $folderName

        # Una carpeta declarada que no existe significa que faltan scripts que alguien
        # espera que se apliquen. Omitirla en silencio seria un fallo invisible.
        if (-not (Test-Path -LiteralPath $folderFullPath -PathType Container)) {
            throw "La carpeta declarada '$folderName' no existe en disco. Ruta esperada: $folderFullPath"
        }

        $scriptFolders.Add([pscustomobject]@{
            Name     = $folderName
            Order    = $order
            FullPath = (Resolve-Path -LiteralPath $folderFullPath).Path
        })

        $order++
    }

    # --- Carpeta de aprovisionamiento (opcional) ---
    # Sus scripts crean la base de datos destino. Se ejecutan contra la base de
    # mantenimiento y SOLO cuando el sondeo de conexion falla.
    $bootstrapFolder = $null

    if ($propertyNames -contains 'bootstrapFolder') {
        $declaredBootstrap = $config.bootstrapFolder

        if ($null -ne $declaredBootstrap -and -not [string]::IsNullOrWhiteSpace([string]$declaredBootstrap)) {
            $bootstrapName = ([string]$declaredBootstrap).Replace('\', '/').Trim('/')
            $bootstrapFullPath = Join-Path -Path $ScriptsRoot -ChildPath $bootstrapName

            if (-not (Test-Path -LiteralPath $bootstrapFullPath -PathType Container)) {
                throw "La carpeta de aprovisionamiento '$bootstrapName' no existe en disco. Ruta esperada: $bootstrapFullPath"
            }

            $bootstrapFolder = [pscustomobject]@{
                Name     = $bootstrapName
                Order    = 0
                FullPath = (Resolve-Path -LiteralPath $bootstrapFullPath).Path
            }
        }
    }

    return [pscustomobject]@{
        ScriptFolders   = $scriptFolders.ToArray()
        MigrationsTable = $tableName
        BootstrapFolder = $bootstrapFolder
    }
}

function Import-DotEnvFile {
    <#
    .SYNOPSIS
        Carga las variables de un archivo .env en el entorno del proceso.
    .DESCRIPTION
        Sin esto, cada persona tendria que exportar cinco o seis variables a mano en cada
        terminal nueva, y olvidarse de una produce un error de arranque que parece un fallo
        del runner. Con el archivo, 'pwsh -File db/Run-Migrations.ps1' funciona tal cual.

        Una variable YA definida en el entorno tiene prioridad sobre el archivo: asi un
        pipeline o una sesion puntual pueden sobrescribir un valor sin editar nada.

        El archivo .env esta en .gitignore y nunca se versiona. El versionado es
        .env.example, que solo lleva marcadores.
    .OUTPUTS
        Int. Cantidad de variables cargadas desde el archivo.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return 0
    }

    $loadedCount = 0

    foreach ($line in (Get-Content -LiteralPath $Path)) {
        $trimmedLine = $line.Trim()

        if ([string]::IsNullOrWhiteSpace($trimmedLine) -or $trimmedLine.StartsWith('#')) {
            continue
        }

        # Se tolera el prefijo 'export', habitual en archivos .env compartidos con Linux.
        if ($trimmedLine.StartsWith('export ')) {
            $trimmedLine = $trimmedLine.Substring(7).Trim()
        }

        $separatorIndex = $trimmedLine.IndexOf('=')
        if ($separatorIndex -lt 1) {
            continue
        }

        $variableName = $trimmedLine.Substring(0, $separatorIndex).Trim()
        $variableValue = $trimmedLine.Substring($separatorIndex + 1).Trim()

        if ($variableName -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') {
            continue
        }

        # Se quitan las comillas envolventes, si las hay.
        if ($variableValue.Length -ge 2 -and
            (($variableValue.StartsWith('"') -and $variableValue.EndsWith('"')) -or
             ($variableValue.StartsWith("'") -and $variableValue.EndsWith("'")))) {
            $variableValue = $variableValue.Substring(1, $variableValue.Length - 2)
        }

        if ([string]::IsNullOrWhiteSpace($variableValue)) {
            continue
        }

        $existingValue = [Environment]::GetEnvironmentVariable($variableName)
        if (-not [string]::IsNullOrWhiteSpace($existingValue)) {
            continue
        }

        [Environment]::SetEnvironmentVariable($variableName, $variableValue)
        $loadedCount++
    }

    return $loadedCount
}

function Get-PsqlMode {
    <#
    .SYNOPSIS
        Determina si psql se invocara dentro de un contenedor Docker o localmente.
    .DESCRIPTION
        La decision es explicita, no automatica: depende unicamente de que
        PSQL_DOCKER_CONTAINER este definida. No hay adivinanza ni respaldo silencioso de un
        modo al otro, para que el operador sepa siempre por donde esta hablando el runner.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    $containerName = [Environment]::GetEnvironmentVariable('PSQL_DOCKER_CONTAINER')
    if (-not [string]::IsNullOrWhiteSpace($containerName)) {
        return 'Docker'
    }

    return 'Local'
}

function Test-RequiredEnvironmentVariable {
    <#
    .SYNOPSIS
        Devuelve los nombres de las variables de conexion requeridas que faltan.
    .OUTPUTS
        String[]. Array vacio si estan todas definidas.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Local', 'Docker')]
        [string] $Mode
    )

    $missing = [System.Collections.Generic.List[string]]::new()

    foreach ($variableName in $script:RequiredEnvironmentVariablesByMode[$Mode]) {
        $value = [Environment]::GetEnvironmentVariable($variableName)
        if ([string]::IsNullOrWhiteSpace($value)) {
            $missing.Add($variableName)
        }
    }

    return $missing.ToArray()
}

function Test-DockerContainerRunning {
    <#
    .SYNOPSIS
        Indica si el contenedor indicado esta en ejecucion.
    .DESCRIPTION
        Se comprueba antes de intentar nada para poder dar un mensaje util. Sin esta
        verificacion, el operador recibiria un escueto "No such container" de docker en
        medio de la salida del runner.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [string] $DockerPath,

        [Parameter(Mandatory)]
        [string] $ContainerName
    )

    $previousPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        # El anclaje ^...$ evita que un nombre parcial coincida con otro contenedor.
        $matchedId = & $DockerPath 'ps' '--quiet' '--filter' "name=^$ContainerName$" 2>&1
    }
    finally {
        $ErrorActionPreference = $previousPreference
    }

    return (-not [string]::IsNullOrWhiteSpace(($matchedId | Out-String).Trim()))
}

function Resolve-PsqlCommand {
    <#
    .SYNOPSIS
        Resuelve como invocar psql, en modo docker o local.
    .DESCRIPTION
        Devuelve un objeto con el ejecutable a lanzar y los argumentos base que preceden a
        los de psql. El resto del runner no necesita saber en que modo esta.

        En modo docker se usa 'docker exec -i', y las credenciales viajan con '-e VAR' SIN
        valor, que hace que docker tome el valor del entorno del propio host. Asi la
        contrasena nunca aparece en la linea de comandos ni en la lista de procesos.

        No lanza excepcion cuando algo falta: devuelve Available = $false y el problema
        descrito, para que el llamador emita el mensaje y el exit code 4.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Local', 'Docker')]
        [string] $Mode
    )

    if ($Mode -eq 'Docker') {
        $containerName = [Environment]::GetEnvironmentVariable('PSQL_DOCKER_CONTAINER')

        $dockerCommand = Get-Command -Name 'docker' -CommandType Application -ErrorAction SilentlyContinue |
            Select-Object -First 1

        if ($null -eq $dockerCommand) {
            return [pscustomobject]@{
                Mode          = 'Docker'
                Available     = $false
                FilePath      = ''
                BaseArguments = @()
                Description   = "contenedor '$containerName'"
                Problem       = "PSQL_DOCKER_CONTAINER esta definida ('$containerName'), pero no se encontro el ejecutable docker en el PATH."
            }
        }

        if (-not (Test-DockerContainerRunning -DockerPath $dockerCommand.Source -ContainerName $containerName)) {
            return [pscustomobject]@{
                Mode          = 'Docker'
                Available     = $false
                FilePath      = ''
                BaseArguments = @()
                Description   = "contenedor '$containerName'"
                Problem       = "El contenedor '$containerName' no esta en ejecucion. Verifique el nombre con 'docker ps' y que el contenedor este levantado."
            }
        }

        return [pscustomobject]@{
            Mode          = 'Docker'
            Available     = $true
            FilePath      = $dockerCommand.Source
            BaseArguments = @(
                'exec'
                '--interactive'
                '--env', 'PGDATABASE'
                '--env', 'PGUSER'
                '--env', 'PGPASSWORD'
                $containerName
                'psql'
            )
            Description   = "contenedor '$containerName'"
            Problem       = ''
        }
    }

    # --- Modo local ---
    $configuredPath = [Environment]::GetEnvironmentVariable('PSQL_PATH')
    if (-not [string]::IsNullOrWhiteSpace($configuredPath)) {
        if (Test-Path -LiteralPath $configuredPath -PathType Leaf) {
            return [pscustomobject]@{
                Mode          = 'Local'
                Available     = $true
                FilePath      = (Resolve-Path -LiteralPath $configuredPath).Path
                BaseArguments = @()
                Description   = 'psql local (PSQL_PATH)'
                Problem       = ''
            }
        }
        # PSQL_PATH definida pero apuntando a un archivo inexistente: se informa y se
        # continua buscando en el PATH, en lugar de fallar en silencio.
        Write-RunnerMessage -Level 'Info' -Message "Aviso: PSQL_PATH apunta a una ruta que no existe ($configuredPath). Se buscara psql en el PATH."
    }

    $psqlCommand = Get-Command -Name 'psql' -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1

    if ($null -ne $psqlCommand) {
        return [pscustomobject]@{
            Mode          = 'Local'
            Available     = $true
            FilePath      = $psqlCommand.Source
            BaseArguments = @()
            Description   = 'psql local (PATH)'
            Problem       = ''
        }
    }

    return [pscustomobject]@{
        Mode          = 'Local'
        Available     = $false
        FilePath      = ''
        BaseArguments = @()
        Description   = 'psql local'
        Problem       = 'No se encontro el ejecutable psql en el PATH.'
    }
}

#endregion


#region Interaccion con psql

function Invoke-Psql {
    <#
    .SYNOPSIS
        Punto UNICO de invocacion de psql en todo el runner.
    .DESCRIPTION
        Devuelve el codigo de salida original de psql y su salida combinada (stdout y
        stderr). No interpreta ni resume el texto: se conserva literal para poder
        reproducir el mensaje original de Postgres ante un fallo.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [pscustomobject] $PsqlCommand,

        [Parameter(Mandatory)]
        [string[]] $Arguments,

        [Parameter()]
        [AllowEmptyString()]
        [string] $StdinContent
    )

    $executable = $PsqlCommand.FilePath
    $allArguments = @($PsqlCommand.BaseArguments) + $Arguments

    # psql escribe avisos y errores en stderr. Con $ErrorActionPreference = 'Stop', la
    # redireccion 2>&1 convertiria esas lineas en excepciones y perderiamos el mensaje
    # original, que es justamente lo que hay que mostrar.
    $previousPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'

    try {
        if ($PSBoundParameters.ContainsKey('StdinContent')) {
            # El contenido del script viaja por la entrada estandar en lugar de por una
            # ruta de archivo. Es obligatorio en modo docker, donde las rutas del host no
            # existen dentro del contenedor, y funciona igual en modo local.
            $rawOutput = $StdinContent | & $executable @allArguments 2>&1
        }
        else {
            $rawOutput = & $executable @allArguments 2>&1
        }
        # $LASTEXITCODE debe leerse en la linea inmediata siguiente: cualquier otro
        # comando externo lo sobrescribe.
        $exitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previousPreference
    }

    $outputText = ''
    if ($null -ne $rawOutput) {
        $outputText = (@($rawOutput) | ForEach-Object { $_.ToString() }) -join [Environment]::NewLine
    }

    return [pscustomobject]@{
        ExitCode = $exitCode
        Output   = $outputText
    }
}

function Convert-PsqlExitCode {
    <#
    .SYNOPSIS
        Traduce el codigo de salida de psql al del runner.
    .DESCRIPTION
        Los codigos de psql NO se propagan tal cual: psql usa 3 para "error en el script",
        que en la tabla del runner significa "falta una variable de entorno". Propagarlo
        haria que un pipeline diagnosticara mal el fallo.

        psql: 0 = exito | 1 = error propio de psql | 2 = fallo de conexion
              3 = error en el script con ON_ERROR_STOP=1
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)]
        [int] $PsqlExitCode
    )

    switch ($PsqlExitCode) {
        0       { return $script:ExitSuccess }
        2       { return $script:ExitConnectionFailure }
        default { return $script:ExitScriptFailure }
    }
}

function Test-DatabaseConnection {
    <#
    .SYNOPSIS
        Sondea la conexion antes de hacer cualquier otra cosa contra la base.
    .DESCRIPTION
        Es el unico punto donde un fallo de conexion se distingue sin ambiguedad de un
        fallo de script. Tambien cubre el caso de que PGDATABASE no exista, que es lo que
        dispara el aprovisionamiento.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [pscustomobject] $PsqlCommand
    )

    $result = Invoke-Psql -PsqlCommand $PsqlCommand -Arguments @(
        '-w'
        '-t'
        '-A'
        '-v', 'ON_ERROR_STOP=1'
        '-c', 'SELECT 1'
    )

    return [pscustomobject]@{
        Success = ($result.ExitCode -eq 0)
        Output  = $result.Output
    }
}

function Get-MaintenanceDatabase {
    <#
    .SYNOPSIS
        Devuelve la base de datos de mantenimiento contra la que se aprovisiona.
    .DESCRIPTION
        Es la base a la que hay que conectarse para poder ejecutar CREATE DATABASE, porque
        la base destino todavia no existe. Se toma de PGMAINTENANCEDB, con 'postgres' por
        defecto, que existe en toda instalacion estandar de Postgres.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    $configured = [Environment]::GetEnvironmentVariable('PGMAINTENANCEDB')
    if (-not [string]::IsNullOrWhiteSpace($configured)) {
        return $configured
    }

    return $script:DefaultMaintenanceDatabase
}

function Invoke-DatabaseBootstrap {
    <#
    .SYNOPSIS
        Ejecuta los scripts de aprovisionamiento para crear la base de datos destino.
    .DESCRIPTION
        Se invoca UNICAMENTE cuando el sondeo de conexion fallo, de modo que en una base ya
        existente esta carpeta nunca se toca. Esa es su idempotencia a nivel de runner, ademas
        de la que tenga cada script.

        Dos diferencias deliberadas respecto de una migracion normal, ambas obligadas por
        Postgres y contempladas como excepcion acotada en el Principio IV:

          1. Se conecta a la base de MANTENIMIENTO con -d, no a PGDATABASE, que es
             justamente la que aun no existe.
          2. NO usa -1. CREATE DATABASE no puede ejecutarse dentro de un bloque de
             transaccion; con -1 fallaria con "CREATE DATABASE cannot run inside a
             transaction block". Se conserva ON_ERROR_STOP=1.

        Estos scripts NO se registran en schema_migrations: corren contra otra base de datos,
        y la tabla de control ni siquiera existe todavia.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [pscustomobject] $PsqlCommand,

        [Parameter(Mandatory)]
        [pscustomobject] $BootstrapFolder,

        [Parameter(Mandatory)]
        [string] $MaintenanceDatabase
    )

    $bootstrapScripts = @(Get-MigrationScript -ScriptFolders @($BootstrapFolder))

    if ($bootstrapScripts.Count -eq 0) {
        return [pscustomobject]@{
            Success      = $false
            AppliedCount = 0
            Output       = "La carpeta de aprovisionamiento '$($BootstrapFolder.Name)' no contiene ningun archivo .sql."
        }
    }

    $validationErrors = @(Test-MigrationScriptSet -Scripts $bootstrapScripts)
    if ($validationErrors.Count -gt 0) {
        return [pscustomobject]@{
            Success      = $false
            AppliedCount = 0
            Output       = ($validationErrors | ForEach-Object { "  - $_" }) -join [Environment]::NewLine
        }
    }

    $appliedCount = 0

    foreach ($bootstrapScript in $bootstrapScripts) {
        Write-RunnerMessage -Message "[aprovisiona] $($bootstrapScript.ScriptName) ..."

        # El contenido viaja por stdin y se lee con '-f -'. En modo docker la ruta del host
        # no existe dentro del contenedor, asi que pasarla con '-f <ruta>' fallaria.
        $bootstrapContent = [System.IO.File]::ReadAllText($bootstrapScript.FullPath)

        $result = Invoke-Psql -PsqlCommand $PsqlCommand -StdinContent $bootstrapContent -Arguments @(
            '-w'
            '-v', 'ON_ERROR_STOP=1'
            '-d', $MaintenanceDatabase
            '-f', '-'
        )

        if ($result.ExitCode -ne 0) {
            return [pscustomobject]@{
                Success      = $false
                AppliedCount = $appliedCount
                Output       = "El script $($bootstrapScript.ScriptName) fallo.$([Environment]::NewLine)Mensaje original de psql:$([Environment]::NewLine)$($result.Output)"
            }
        }

        Write-RunnerMessage -Level 'Success' -Message "[    OK     ] $($bootstrapScript.ScriptName)"
        $appliedCount++
    }

    return [pscustomobject]@{
        Success      = $true
        AppliedCount = $appliedCount
        Output       = ''
    }
}

function Initialize-MigrationTable {
    <#
    .SYNOPSIS
        Crea la tabla de control si no existe y le agrega la columna de huella si falta.
    .DESCRIPTION
        Idempotente y no destructivo. CREATE TABLE IF NOT EXISTS no agrega columnas a una
        tabla preexistente, asi que el ALTER cubre las bases migradas por una version
        anterior del runner, sin perder sus filas.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [pscustomobject] $PsqlCommand,

        [Parameter(Mandatory)]
        [string] $TableName
    )

    $bootstrapSql = @"
CREATE TABLE IF NOT EXISTS $TableName (
    script_name  VARCHAR(255) PRIMARY KEY,
    applied_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    content_hash VARCHAR(64)
);
ALTER TABLE $TableName ADD COLUMN IF NOT EXISTS content_hash VARCHAR(64);
"@

    $result = Invoke-Psql -PsqlCommand $PsqlCommand -Arguments @(
        '-w'
        '-v', 'ON_ERROR_STOP=1'
        '-1'
        '-c', $bootstrapSql
    )

    return [pscustomobject]@{
        Success = ($result.ExitCode -eq 0)
        Output  = $result.Output
    }
}

#endregion


#region Descubrimiento y validacion de scripts

function Get-MigrationScript {
    <#
    .SYNOPSIS
        Descubre los scripts .sql y los devuelve en orden de ejecucion.
    .DESCRIPTION
        Orden en dos niveles: primero el orden en que las carpetas estan declaradas en la
        configuracion, y dentro de cada carpeta el prefijo numerico interpretado como
        NUMERO. Asi 00010_ va despues de 0009_, que un ordenamiento textual invertiria.

        No recorre subcarpetas.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory)]
        [pscustomobject[]] $ScriptFolders
    )

    $discovered = [System.Collections.Generic.List[pscustomobject]]::new()

    foreach ($folder in $ScriptFolders) {
        $files = @(Get-ChildItem -LiteralPath $folder.FullPath -Filter '*.sql' -File)

        foreach ($file in $files) {
            $prefixMatch = [regex]::Match($file.Name, '^(\d+)_')

            $hasPrefix = $prefixMatch.Success
            $prefix = if ($hasPrefix) { [int]$prefixMatch.Groups[1].Value } else { [int]::MaxValue }

            $discovered.Add([pscustomobject]@{
                # El separador se normaliza a '/' incluso en Windows: si el identificador
                # llevara '\', el mismo script quedaria registrado dos veces al compartir
                # la base de datos entre sistemas distintos.
                ScriptName  = "$($folder.Name)/$($file.Name)"
                FileName    = $file.Name
                FolderName  = $folder.Name
                FullPath    = $file.FullName
                FolderOrder = $folder.Order
                Prefix      = $prefix
                HasPrefix   = $hasPrefix
                ContentHash = (Get-ContentHash -Path $file.FullName)
            })
        }
    }

    return @($discovered | Sort-Object -Property FolderOrder, Prefix, FileName)
}

function Test-MigrationScriptSet {
    <#
    .SYNOPSIS
        Valida el conjunto completo de scripts ANTES de ejecutar cualquiera.
    .DESCRIPTION
        Abortar aqui es seguro: todavia no se aplico nada. Devuelve la lista de errores;
        vacia significa conjunto valido.

        Los prefijos repetidos entre carpetas DISTINTAS no son error: el orden entre ellos
        ya lo determina el orden de las carpetas.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [pscustomobject[]] $Scripts
    )

    $errors = [System.Collections.Generic.List[string]]::new()

    foreach ($migrationScript in $Scripts) {
        if (-not $migrationScript.HasPrefix) {
            $errors.Add("El archivo '$($migrationScript.ScriptName)' no tiene prefijo numerico. Su posicion en la secuencia seria indefinida.")
        }

        if ($migrationScript.ScriptName.Length -gt $script:MaxScriptNameLength) {
            $errors.Add("La ruta '$($migrationScript.ScriptName)' tiene $($migrationScript.ScriptName.Length) caracteres y supera el maximo de $($script:MaxScriptNameLength) del identificador en la tabla de control.")
        }
    }

    # Unicidad del prefijo DENTRO de cada carpeta.
    $scriptsWithPrefix = @($Scripts | Where-Object { $_.HasPrefix })
    $groupedByFolder = $scriptsWithPrefix | Group-Object -Property FolderName

    foreach ($folderGroup in $groupedByFolder) {
        $duplicatedPrefixes = $folderGroup.Group |
            Group-Object -Property Prefix |
            Where-Object { $_.Count -gt 1 }

        foreach ($duplicate in $duplicatedPrefixes) {
            $fileNames = ($duplicate.Group | ForEach-Object { $_.FileName }) -join ', '
            $errors.Add("La carpeta '$($folderGroup.Name)' tiene el prefijo $($duplicate.Name) repetido en: $fileNames. El orden relativo seria ambiguo.")
        }
    }

    return $errors.ToArray()
}

#endregion


#region Huellas de contenido

function Get-ContentHash {
    <#
    .SYNOPSIS
        Calcula la huella SHA-256 del contenido normalizado de un archivo.
    .DESCRIPTION
        La normalizacion (finales de linea a LF, UTF-8 sin BOM) es indispensable: con
        core.autocrlf=true, Git materializa CRLF en Windows y LF en Linux. Sin normalizar,
        el mismo contenido logico daria huellas distintas segun la maquina y el runner
        abortaria con una falsa alarma de "script modificado" en cuanto dos personas con
        sistemas distintos compartieran la base de datos.

        Detecta cualquier cambio real de contenido, incluidos comentarios y espacios: el
        runner no interpreta SQL y no puede distinguir un cambio inocuo de uno
        significativo, asi que ante la duda avisa.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    # ReadAllText detecta y descarta el BOM, de modo que agregarlo o quitarlo no altera
    # la huella.
    $rawText = [System.IO.File]::ReadAllText($Path)
    $normalizedText = $rawText.Replace("`r`n", "`n").Replace("`r", "`n")

    $encoding = [System.Text.UTF8Encoding]::new($false)
    $contentBytes = $encoding.GetBytes($normalizedText)

    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hashBytes = $sha256.ComputeHash($contentBytes)
    }
    finally {
        $sha256.Dispose()
    }

    return [System.BitConverter]::ToString($hashBytes).Replace('-', '').ToLowerInvariant()
}

function Get-AppliedMigration {
    <#
    .SYNOPSIS
        Lee de una sola consulta todas las migraciones ya aplicadas.
    .DESCRIPTION
        Devuelve un hashtable ScriptName -> ContentHash para poder cruzar en O(1).
        Se usa agregacion JSON en lugar de una salida delimitada porque elimina la
        ambiguedad del separador: Postgres se encarga del escapado y PowerShell tiene el
        parser incorporado.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)]
        [pscustomobject] $PsqlCommand,

        [Parameter(Mandatory)]
        [string] $TableName
    )

    $query = "SELECT coalesce(json_agg(json_build_object('script_name', script_name, 'content_hash', content_hash))::text, '[]') FROM $TableName"

    $result = Invoke-Psql -PsqlCommand $PsqlCommand -Arguments @(
        '-w'
        '-t'
        '-A'
        '-v', 'ON_ERROR_STOP=1'
        '-c', $query
    )

    if ($result.ExitCode -ne 0) {
        throw "No se pudo leer la tabla de control '$TableName'. Mensaje original de psql:$([Environment]::NewLine)$($result.Output)"
    }

    $applied = @{}
    $jsonText = $result.Output.Trim()

    if ([string]::IsNullOrWhiteSpace($jsonText)) {
        return $applied
    }

    try {
        $rows = @($jsonText | ConvertFrom-Json)
    }
    catch {
        throw "No se pudo interpretar la respuesta de la tabla de control. Detalle: $($_.Exception.Message)"
    }

    foreach ($row in $rows) {
        if ($null -eq $row) { continue }
        # Una huella nula proviene de una fila registrada por una version anterior del
        # runner. Se representa como cadena vacia = huella desconocida.
        $hashValue = if ($null -eq $row.content_hash) { '' } else { [string]$row.content_hash }
        $applied[[string]$row.script_name] = $hashValue
    }

    return $applied
}

function Compare-MigrationHash {
    <#
    .SYNOPSIS
        Detecta scripts ya aplicados cuyo contenido cambio despues de aplicarse.
    .DESCRIPTION
        Devuelve los ScriptName divergentes. Ignora los de huella desconocida: son filas
        de una version anterior del runner y bloquear por ellas impediria migrar bases ya
        existentes.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [pscustomobject[]] $Scripts,

        [Parameter(Mandatory)]
        [hashtable] $AppliedMigrations
    )

    $divergent = [System.Collections.Generic.List[string]]::new()

    foreach ($migrationScript in $Scripts) {
        if (-not $AppliedMigrations.ContainsKey($migrationScript.ScriptName)) {
            continue
        }

        $registeredHash = $AppliedMigrations[$migrationScript.ScriptName]

        if ([string]::IsNullOrWhiteSpace($registeredHash)) {
            continue
        }

        if ($registeredHash -ne $migrationScript.ContentHash) {
            $divergent.Add($migrationScript.ScriptName)
        }
    }

    return $divergent.ToArray()
}

#endregion


#region Ejecucion

function Invoke-MigrationScript {
    <#
    .SYNOPSIS
        Aplica un script y registra su aplicacion en la MISMA transaccion.
    .DESCRIPTION
        La opcion -1 envuelve todo lo que psql procesa en un unico BEGIN/COMMIT, y psql
        procesa -f y -c en el orden en que se pasan. Asi el INSERT en la tabla de control
        cae dentro de la transaccion del propio script: o se aplica todo o no se aplica
        nada. Con dos invocaciones separadas existiria una ventana en la que el script
        queda aplicado pero sin registrar.

        Los valores viajan como variables de psql y se referencian con :'nombre', que psql
        escapa como literal SQL. El prefijo mig_ evita colisionar con texto del propio
        archivo .sql, porque psql tambien interpola variables dentro del archivo.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [pscustomobject] $PsqlCommand,

        [Parameter(Mandatory)]
        [pscustomobject] $Script,

        [Parameter(Mandatory)]
        [string] $TableName
    )

    # El contenido viaja por stdin y se lee con '-f -'. En modo docker la ruta del host no
    # existe dentro del contenedor. Se envia el texto CRUDO: la normalizacion de finales de
    # linea es solo para calcular la huella, no para ejecutar.
    $scriptContent = [System.IO.File]::ReadAllText($Script.FullPath)

    # El INSERT se ANEXA al mismo flujo de stdin en lugar de pasarlo con '-c'. Es
    # obligatorio: psql NO interpola sus variables (:'nombre') dentro de -c, porque esa
    # cadena se envia al servidor tal cual. Solo las expande al procesar un archivo o la
    # entrada estandar. Con -c, el servidor recibiria los dos puntos literales y fallaria
    # con "syntax error at or near ':'".
    #
    # Al ir en el mismo flujo y bajo -1, el registro sigue cayendo dentro de la misma
    # transaccion que el script: o se aplica todo, o no se aplica nada.
    $insertStatement = "INSERT INTO $TableName (script_name, content_hash) VALUES (:'mig_script_name', :'mig_content_hash');"
    $stdinPayload = $scriptContent + [Environment]::NewLine + $insertStatement + [Environment]::NewLine

    $result = Invoke-Psql -PsqlCommand $PsqlCommand -StdinContent $stdinPayload -Arguments @(
        '-w'
        '-v', 'ON_ERROR_STOP=1'
        '-1'
        '-v', "mig_script_name=$($Script.ScriptName)"
        '-v', "mig_content_hash=$($Script.ContentHash)"
        '-f', '-'
    )

    return [pscustomobject]@{
        Success      = ($result.ExitCode -eq 0)
        Output       = $result.Output
        RunnerExitCode = (Convert-PsqlExitCode -PsqlExitCode $result.ExitCode)
    }
}

#endregion


#region Flujo principal

function Invoke-Migration {
    <#
    .SYNOPSIS
        Orquesta el flujo completo y devuelve el codigo de salida del runner.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)]
        [string] $ConfigPath,

        [Parameter(Mandatory)]
        [string] $ScriptsRoot,

        [Parameter()]
        [switch] $PreviewOnly
    )

    Write-RunnerMessage -Message 'Runner de migraciones - Flowboard'

    # --- Paso 0: cargar .env, si existe ---
    # Va antes que todo lo demas porque define el modo de invocacion y las credenciales.
    $envFilePath = Join-Path -Path $ScriptsRoot -ChildPath '.env'
    $loadedVariables = Import-DotEnvFile -Path $envFilePath
    if ($loadedVariables -gt 0) {
        Write-RunnerMessage -Message "Configuracion cargada desde .env ($loadedVariables variables)."
    }

    # --- Paso 1: configuracion ---
    try {
        $configuration = Get-RunnerConfiguration -ConfigPath $ConfigPath -ScriptsRoot $ScriptsRoot
    }
    catch {
        Write-RunnerMessage -Level 'Error' -Message "ERROR: configuracion invalida.$([Environment]::NewLine)$($_.Exception.Message)"
        return $script:ExitScriptFailure
    }

    $declaredFolderNames = ($configuration.ScriptFolders | ForEach-Object { $_.Name }) -join ', '
    Write-RunnerMessage -Message "Carpetas declaradas: $declaredFolderNames"

    # --- Paso 2: variables de entorno, segun el modo de invocacion ---
    # El modo se determina antes que nada porque cambia que variables son obligatorias:
    # en modo docker, PGHOST y PGPORT no aplican.
    $psqlMode = Get-PsqlMode

    # El @() es obligatorio: PowerShell desenvuelve un array vacio a $null al retornarlo
    # desde una funcion, y con Set-StrictMode acceder a .Count sobre $null lanza error.
    $missingVariables = @(Test-RequiredEnvironmentVariable -Mode $psqlMode)
    if ($missingVariables.Count -gt 0) {
        $missingList = $missingVariables -join ', '
        $plural = if ($missingVariables.Count -eq 1) { 'la variable de entorno requerida' } else { 'las variables de entorno requeridas' }

        $modeHint = if ($psqlMode -eq 'Docker') {
            "Modo detectado: DOCKER (contenedor '$([Environment]::GetEnvironmentVariable('PSQL_DOCKER_CONTAINER'))')."
        }
        else {
            @"
Modo detectado: LOCAL, porque PSQL_DOCKER_CONTAINER no esta definida.
Si su Postgres corre en Docker, defina PSQL_DOCKER_CONTAINER con el nombre del
contenedor: en ese modo no hacen falta PGHOST ni PGPORT.
"@
        }

        $envFileHint = if (Test-Path -LiteralPath $envFilePath -PathType Leaf) {
            "Se leyo $envFilePath, pero no define esas variables."
        }
        else {
            "No existe $envFilePath. Copie .env.example como .env y complete los valores; el runner lo carga solo."
        }

        Write-RunnerMessage -Level 'Error' -Message @"
ERROR: falta $plural $missingList.

$modeHint
$envFileHint
"@
        return $script:ExitMissingEnvVar
    }

    # --- Paso 3: disponibilidad de psql ---
    $psqlCommand = Resolve-PsqlCommand -Mode $psqlMode
    if (-not $psqlCommand.Available) {
        Write-RunnerMessage -Level 'Error' -Message @"
ERROR: no hay un cliente psql disponible.
$($psqlCommand.Problem)

Tiene dos opciones:
  - Postgres en Docker: defina PSQL_DOCKER_CONTAINER con el nombre del contenedor
    (verifiquelo con 'docker ps'). El runner usara el psql que ya vive dentro de el,
    sin instalar nada en Windows.
  - Postgres local: instale el cliente de Postgres y agreguelo al PATH, o defina
    PSQL_PATH con la ruta completa a psql.exe.
"@
        return $script:ExitPsqlNotFound
    }

    Write-RunnerMessage -Message "Cliente psql: $($psqlCommand.Description)"

    # --- Paso 4: conexion, con aprovisionamiento automatico si la base no existe ---
    $targetDatabase = [Environment]::GetEnvironmentVariable('PGDATABASE')

    # En modo docker, el host y el puerto del anfitrion no describen nada util: psql corre
    # DENTRO del contenedor. El destino se identifica por el contenedor.
    $targetDescription = if ($psqlMode -eq 'Docker') {
        "$targetDatabase en el $($psqlCommand.Description)"
    }
    else {
        $targetHost = [Environment]::GetEnvironmentVariable('PGHOST')
        $targetPort = [Environment]::GetEnvironmentVariable('PGPORT')
        "$targetDatabase en ${targetHost}:${targetPort}"
    }

    $connection = Test-DatabaseConnection -PsqlCommand $psqlCommand

    if (-not $connection.Success) {

        if ($null -eq $configuration.BootstrapFolder) {
            Write-RunnerMessage -Level 'Error' -Message @"
ERROR: no se pudo conectar a $targetDescription.
Mensaje original de psql:
$($connection.Output)
"@
            return $script:ExitConnectionFailure
        }

        $maintenanceDatabase = Get-MaintenanceDatabase

        Write-RunnerMessage -Message ''
        Write-RunnerMessage -Message "La base de datos $targetDatabase no respondio. Intentando aprovisionarla con los scripts de '$($configuration.BootstrapFolder.Name)' contra la base de mantenimiento '$maintenanceDatabase'."

        $bootstrap = Invoke-DatabaseBootstrap -PsqlCommand $PsqlCommand -BootstrapFolder $configuration.BootstrapFolder -MaintenanceDatabase $maintenanceDatabase

        if (-not $bootstrap.Success) {
            Write-RunnerMessage -Level 'Error' -Message @"
ERROR: fallo el aprovisionamiento de la base de datos.
$($bootstrap.Output)

Verifique que el usuario $([Environment]::GetEnvironmentVariable('PGUSER')) pueda conectarse a
la base de mantenimiento '$maintenanceDatabase' y tenga permiso para crear bases de datos.
Si esa base se llama distinto en su servidor, definala en la variable PGMAINTENANCEDB.
"@
            return $script:ExitConnectionFailure
        }

        # Segundo sondeo: el aprovisionamiento pudo terminar sin error y aun asi no haber
        # creado la base que indica PGDATABASE. Continuar aqui dejaria el fallo invisible.
        $connection = Test-DatabaseConnection -PsqlCommand $psqlCommand

        if (-not $connection.Success) {
            Write-RunnerMessage -Level 'Error' -Message @"
ERROR: el aprovisionamiento se ejecuto sin errores, pero la base de datos $targetDatabase
sigue sin existir.

Esto ocurre cuando los scripts de '$($configuration.BootstrapFolder.Name)' crean una base con un
nombre distinto del que indica PGDATABASE. Revise que el nombre creado por esos scripts
coincida exactamente con PGDATABASE ($targetDatabase).

Mensaje original de psql:
$($connection.Output)
"@
            return $script:ExitConnectionFailure
        }

        Write-RunnerMessage -Level 'Success' -Message "Base de datos $targetDatabase aprovisionada ($($bootstrap.AppliedCount) script(s) de arranque)."
        Write-RunnerMessage -Message ''
    }

    Write-RunnerMessage -Message "Conexion verificada: $targetDescription"

    # --- Paso 5: tabla de control ---
    $tableSetup = Initialize-MigrationTable -PsqlCommand $PsqlCommand -TableName $configuration.MigrationsTable
    if (-not $tableSetup.Success) {
        Write-RunnerMessage -Level 'Error' -Message "ERROR: no se pudo preparar la tabla de control '$($configuration.MigrationsTable)'.$([Environment]::NewLine)Mensaje original de psql:$([Environment]::NewLine)$($tableSetup.Output)"
        return $script:ExitScriptFailure
    }

    # --- Paso 6: descubrimiento y validacion estructural ---
    $discoveredScripts = @(Get-MigrationScript -ScriptFolders $configuration.ScriptFolders)

    if ($discoveredScripts.Count -eq 0) {
        Write-RunnerMessage -Level 'Error' -Message "ERROR: no se encontro ningun archivo .sql en las carpetas declaradas ($declaredFolderNames)."
        return $script:ExitScriptFailure
    }

    $validationErrors = @(Test-MigrationScriptSet -Scripts $discoveredScripts)
    if ($validationErrors.Count -gt 0) {
        $errorList = ($validationErrors | ForEach-Object { "  - $_" }) -join [Environment]::NewLine
        Write-RunnerMessage -Level 'Error' -Message "ERROR: el conjunto de scripts no es valido. No se aplico ninguno.$([Environment]::NewLine)$errorList"
        return $script:ExitScriptFailure
    }

    # --- Paso 7: estado aplicado y verificacion de huellas ---
    try {
        $appliedMigrations = Get-AppliedMigration -PsqlCommand $PsqlCommand -TableName $configuration.MigrationsTable
    }
    catch {
        Write-RunnerMessage -Level 'Error' -Message "ERROR: $($_.Exception.Message)"
        return $script:ExitScriptFailure
    }

    $divergentScripts = @(Compare-MigrationHash -Scripts $discoveredScripts -AppliedMigrations $appliedMigrations)
    if ($divergentScripts.Count -gt 0) {
        $divergentList = ($divergentScripts | ForEach-Object { "  - $_" }) -join [Environment]::NewLine
        $plural = if ($divergentScripts.Count -eq 1) { 'script ya aplicado fue modificado' } else { 'scripts ya aplicados fueron modificados' }
        Write-RunnerMessage -Level 'Error' -Message @"
ERROR: $($divergentScripts.Count) $plural despues de aplicarse:
$divergentList

La base de datos no refleja el contenido actual de esos archivos. No se aplico ningun
script. Revierta los cambios o coordine con el equipo antes de volver a ejecutar.
"@
        return $script:ExitScriptFailure
    }

    # --- Paso 8: ejecucion ---
    $pendingScripts = @($discoveredScripts | Where-Object { -not $appliedMigrations.ContainsKey($_.ScriptName) })
    $skippedCount = $discoveredScripts.Count - $pendingScripts.Count

    if ($PreviewOnly) {
        Write-RunnerMessage -Message ''
        Write-RunnerMessage -Message "Modo simulacion: no se ejecutara ningun script ni se escribira en la tabla de control."
        foreach ($migrationScript in $discoveredScripts) {
            if ($appliedMigrations.ContainsKey($migrationScript.ScriptName)) {
                Write-RunnerMessage -Level 'Skip' -Message "[ya aplicado] $($migrationScript.ScriptName)"
            }
            else {
                Write-RunnerMessage -Message "[se aplicaria] $($migrationScript.ScriptName)"
            }
        }
        Write-RunnerMessage -Message ''
        Write-RunnerMessage -Message "Resumen (simulacion): $($pendingScripts.Count) se aplicarian, $skippedCount ya aplicados y omitidos."
        return $script:ExitSuccess
    }

    Write-RunnerMessage -Message ''

    $appliedCount = 0
    $failedScript = $null
    $failureOutput = ''
    $failureExitCode = $script:ExitScriptFailure

    foreach ($migrationScript in $discoveredScripts) {
        if ($appliedMigrations.ContainsKey($migrationScript.ScriptName)) {
            Write-RunnerMessage -Level 'Skip' -Message "[ya aplicado] $($migrationScript.ScriptName)"
            continue
        }

        Write-RunnerMessage -Message "[aplicando  ] $($migrationScript.ScriptName) ..."

        $executionResult = Invoke-MigrationScript -PsqlCommand $PsqlCommand -Script $migrationScript -TableName $configuration.MigrationsTable

        if (-not $executionResult.Success) {
            $failedScript = $migrationScript
            $failureOutput = $executionResult.Output
            $failureExitCode = $executionResult.RunnerExitCode
            break
        }

        Write-RunnerMessage -Level 'Success' -Message "[    OK     ] $($migrationScript.ScriptName)"
        $appliedCount++
    }

    Write-RunnerMessage -Message ''

    if ($null -ne $failedScript) {
        Write-RunnerMessage -Level 'Error' -Message @"
ERROR: el script $($failedScript.ScriptName) fallo. Ejecucion detenida.
Mensaje original de psql:
$failureOutput

Los scripts posteriores NO se ejecutaron.
"@
        Write-RunnerMessage -Message "Resumen: $appliedCount aplicados, $skippedCount ya aplicados y omitidos, 1 fallido."
        return $failureExitCode
    }

    Write-RunnerMessage -Level 'Success' -Message "Resumen: $appliedCount aplicados, $skippedCount ya aplicados y omitidos, 0 fallidos."
    return $script:ExitSuccess
}

#endregion


# --- Punto de entrada ---

if ([string]::IsNullOrWhiteSpace($ScriptsRoot)) {
    $ScriptsRoot = (Resolve-Path -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath '..')).Path
}

if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    $ConfigPath = Join-Path -Path $PSScriptRoot -ChildPath 'migrations.config.json'
}

$runnerExitCode = Invoke-Migration -ConfigPath $ConfigPath -ScriptsRoot $ScriptsRoot -PreviewOnly:$WhatIfPreference

exit $runnerExitCode
