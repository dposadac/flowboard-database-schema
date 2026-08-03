-- db/scripts/0006_create_columnas.sql
-- Corresponde a la entidad "Columna" del diagrama. orden es NUMERIC (fraccionario)
-- para soportar reordenamiento sin reindexar toda la columna.

CREATE TABLE IF NOT EXISTS columnas (
    id                   UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    nombre               VARCHAR(100) NOT NULL,
    orden                NUMERIC NOT NULL,
    proyecto_id          UUID NOT NULL,
    fecha_creacion       TIMESTAMPTZ NOT NULL DEFAULT now(),
    fecha_actualizacion  TIMESTAMPTZ NULL,
    CONSTRAINT fk_columnas_proyecto
        FOREIGN KEY (proyecto_id) REFERENCES proyectos (id)
);
