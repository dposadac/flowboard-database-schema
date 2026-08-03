-- db/scripts/0001_create_usuarios.sql
-- Requerido para gen_random_uuid(). Idempotente: no falla si ya existe.
CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE TABLE IF NOT EXISTS usuarios (
    id                   UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    nombre               VARCHAR(150) NOT NULL,
    correo               VARCHAR(150) NOT NULL UNIQUE CHECK (correo = lower(correo)),
    contrasena           TEXT NOT NULL,
    fecha_creacion       TIMESTAMPTZ NOT NULL DEFAULT now(),
    fecha_actualizacion  TIMESTAMPTZ NULL
);

COMMENT ON TABLE  usuarios                     IS 'Personas que pueden autenticarse en Flowboard.';
COMMENT ON COLUMN usuarios.correo              IS 'Credencial de acceso, siempre en minusculas.';
COMMENT ON COLUMN usuarios.contrasena     IS 'BCrypt(HMAC-SHA256(password, pepper)), work factor 12.';
COMMENT ON COLUMN usuarios.nombre IS 'Nombre del usuario.';

