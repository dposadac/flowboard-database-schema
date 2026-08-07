# flowboard-database-schema

Esquema de base de datos de Flowboard (PostgreSQL) y su runner de migraciones para Windows.

## Estructura

```text
01_CreateDatabase/     Crea la base de datos. El runner lo ejecuta SOLO si la base no existe
02_Tables/             Tablas del esquema
03_Indexes/            Indices
04_Carga_Datos/        Datos maestros y de ejemplo
db/
├── Run-Migrations.ps1        Runner de migraciones
└── migrations.config.json    Carpetas a ejecutar y su orden
```

---

## Runner de migraciones

Aplica los scripts SQL del proyecto contra Postgres, en orden y sin repetir trabajo entre
ejecuciones. Sustituye a herramientas como DbUp o Flyway sin agregar ninguna dependencia.

### Requisitos

| Requisito | Como verificarlo |
|-----------|------------------|
| PowerShell 7 o superior | `$PSVersionTable.PSVersion` |
| Cliente `psql` (PostgreSQL 9.6+) en el PATH, o `PSQL_PATH` definida | `Get-Command psql` |
| Usuario con permiso para crear bases de datos | Solo si la base destino aun no existe |

No hace falta instalar nada mas: ni modulos de PowerShell, ni paquetes NuGet, ni Docker. **No hace
falta crear la base de datos a mano**: el runner la crea si no existe.

### Creacion automatica de la base de datos

Si la base indicada en `PGDATABASE` no responde, el runner:

1. Se conecta a la base de mantenimiento del servidor (`PGMAINTENANCEDB`, por defecto `postgres`).
2. Ejecuta los scripts de `01_CreateDatabase/` para crear la base destino.
3. Vuelve a sondear la conexion.
4. Continua con el resto de las migraciones en la misma ejecucion.

Si la base ya existe, ese paso ni se intenta: la carpeta `01_CreateDatabase/` no se toca.

Esos scripts se ejecutan **sin envolver en transaccion**, porque `CREATE DATABASE` no lo admite, y
**no** se registran en `schema_migrations`, porque corren contra otra base de datos. Es la unica
excepcion a la regla de "una transaccion por script".

> ⚠️ **Defecto conocido en `001_create_database.sql`**: crea una base llamada `daphne`, pero
> condiciona la creacion a la ausencia de `flowboard-db-dev`. Los dos nombres no coinciden, asi
> que con `PGDATABASE=flowboard-db-dev` el aprovisionamiento correra sin error, creara `daphne`, y
> la reconexion fallara con exit code 2 y un mensaje que senala exactamente esa causa.
>
> Para que funcione, el nombre creado por ese script debe coincidir con `PGDATABASE`. Decida cual
> de los dos nombres es el correcto y ajuste el script o la variable.

### Variables de entorno

El runner no acepta datos de conexion por parametro: los lee de las variables que `psql` reconoce
de forma nativa. Asi no hay ninguna credencial en el repositorio.

```powershell
$env:PGHOST     = "localhost"
$env:PGPORT     = "5432"
$env:PGDATABASE = "flowboard-db-dev"
$env:PGUSER     = "postgres"
$env:PGPASSWORD = "<su-password>"
```

Los valores de referencia estan en [`.env.example`](.env.example). Copielo como `.env` para su
uso local: `.env` esta en `.gitignore` y nunca se versiona.

Opcionalmente, si `psql` no esta en el PATH:

```powershell
$env:PSQL_PATH = "C:\Program Files\PostgreSQL\17\bin\psql.exe"
```

### Ejecucion

```powershell
pwsh -File db/Run-Migrations.ps1
```

Para ver que se aplicaria sin ejecutar nada:

```powershell
pwsh -File db/Run-Migrations.ps1 -WhatIf
```

Salida tipica de una ejecucion con pendientes:

```text
Runner de migraciones - Flowboard
Carpetas declaradas: 02_Tables, 03_Indexes, 04_Carga_Datos
Conexion verificada: flowboard-db-dev en localhost:5432

[ya aplicado] 02_Tables/0001_create_usuarios.sql
[aplicando  ] 02_Tables/0002_create_estados_proyecto.sql ...
[    OK     ] 02_Tables/0002_create_estados_proyecto.sql

Resumen: 1 aplicados, 1 ya aplicados y omitidos, 0 fallidos.
```

### Codigos de salida

Pensados para que un pipeline distinga la causa sin leer la consola.

| Codigo | Significado |
|--------|-------------|
| `0` | Exito total |
| `1` | Un script fallo, o la validacion previa fallo |
| `2` | No se pudo conectar a la base de datos (incluye "la base no existe") |
| `3` | Falta una variable de entorno requerida |
| `4` | Cliente `psql` no disponible |

### Como funciona

- **Orden**: recorre las carpetas en el orden declarado en `migrations.config.json` y, dentro de
  cada una, ordena los archivos por su prefijo numerico interpretado como **numero**. Por eso
  `00010_` se aplica despues de `0009_`, y los indices de `03_Indexes/` despues de las tablas de
  `02_Tables/` aunque ambos empiecen por `0001_`.
- **Idempotencia**: mantiene la tabla `schema_migrations` con cada script aplicado. Volver a
  ejecutar no repite nada; agregar un script nuevo aplica solo ese.
- **Transaccion por script**: cada archivo se aplica dentro de una unica transaccion junto con su
  registro. Un error a mitad de archivo revierte ese archivo completo; nunca queda a medias.
- **Fail-fast**: ante el primer error se detiene y no ejecuta los scripts posteriores.
- **Deteccion de cambios**: guarda una huella del contenido de cada script aplicado. Si alguno se
  edita despues de haberse aplicado, el runner aborta antes de tocar la base y le dice cual, en
  lugar de omitirlo en silencio y dejar la base desalineada respecto del repositorio.

### Agregar scripts

Coloque el archivo en la carpeta que corresponda, con un prefijo numerico unico **dentro de esa
carpeta**, y ejecute el runner. No hay que tocar `Run-Migrations.ps1`.

Para incorporar una carpeta nueva, agreguela a `scriptFolders` en `db/migrations.config.json`, en
la posicion del orden que le toque:

```json
{
  "scriptFolders": ["02_Tables", "03_Indexes", "04_Carga_Datos", "05_Vistas"],
  "migrationsTable": "schema_migrations"
}
```

El runner solo recorre las carpetas declaradas: una carpeta del repositorio que no este en esa
lista es invisible para el. Asi es como `01_CreateDatabase/` queda deliberadamente fuera.

### Levantar el entorno

El proyecto **no incluye `docker-compose.yml`** ni ningun archivo de Docker. La secuencia completa
para levantar el esquema en Windows es la documentada arriba, y no requiere pasos manuales mas
alla de tener `psql` y PowerShell 7+ instalados y la base creada:

```powershell
# 1. Definir las variables de conexion (o cargarlas desde su .env)
$env:PGHOST="localhost"; $env:PGPORT="5432"; $env:PGDATABASE="flowboard-db-dev"
$env:PGUSER="postgres";  $env:PGPASSWORD="<su-password>"

# 2. Crear la base si no existe y aplicar el esquema completo, en un solo comando
pwsh -File db/Run-Migrations.ps1
```

Si mas adelante se agrega `docker-compose.yml`, el paso 2 es el comando que debe invocar el
servicio de migraciones.

### Limitaciones conocidas

- **Sin ejecuciones concurrentes**: no hay bloqueo entre procesos. Dos runners simultaneos contra
  la misma base pueden intentar aplicar el mismo script a la vez.
- **Sin rollback**: no existen migraciones descendentes. Para deshacer un cambio se agrega un
  script nuevo que lo revierta.
- **Scripts no transaccionales**: un script que contenga `CREATE INDEX CONCURRENTLY`, `VACUUM` o
  su propio `COMMIT` fallara, porque cada archivo de las carpetas de migracion se ejecuta envuelto
  en una transaccion. La unica carpeta exenta es `bootstrapFolder`.
- **El runner no valida el SQL de bootstrap**: lo ejecuta, pero no interpreta su contenido. Si
  esos scripts crean una base con un nombre distinto de `PGDATABASE`, el runner lo detecta al
  reconectar y falla con un mensaje claro, pero no lo corrige.
