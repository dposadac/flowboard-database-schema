-- 01_CreateDatabase/001_create_database.sql
--
-- Crea la base de datos destino si no existe.
-- Lo ejecuta Run-Migrations.ps1 contra la base de mantenimiento, y SOLO cuando la base
-- destino no responde. CREATE DATABASE no puede correr dentro de una transaccion, por eso
-- este script se ejecuta sin envolver, a diferencia del resto.
--
-- El nombre creado debe coincidir EXACTAMENTE con la variable de entorno PGDATABASE, o el
-- runner fallara al reconectar con exit code 2.
--
-- Lleva comillas dobles porque el nombre contiene guiones.
-- No se fija OWNER a proposito: por defecto queda el usuario que ejecuta la conexion, lo
-- que evita depender de que exista un rol concreto en el servidor.

SELECT 'CREATE DATABASE "flowboard-db-dev-4" WITH ENCODING = ''UTF8'' CONNECTION LIMIT = -1'
WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'flowboard-db-dev-4')\gexec
