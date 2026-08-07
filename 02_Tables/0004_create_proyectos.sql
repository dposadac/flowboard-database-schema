-- db/scripts/0004_create_proyectos.sql
-- Corresponde a la entidad "proyecto" del diagrama. estado_id es FK real hacia
-- estados_proyecto (segunda linea de defensa ademas de la validacion en aplicacion).

CREATE TABLE IF NOT EXISTS proyectos (
    id                   UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    nombre               VARCHAR(200) NOT NULL,
    descripcion          TEXT NOT NULL,
    fecha_inicio         TIMESTAMPTZ NOT NULL,
    fecha_fin            TIMESTAMPTZ NOT NULL,
    estado_id            UUID NOT NULL,
    fecha_creacion       TIMESTAMPTZ NOT NULL DEFAULT now(),
    fecha_actualizacion  TIMESTAMPTZ NULL,
    CONSTRAINT fk_proyectos_estado
        FOREIGN KEY (estado_id) REFERENCES estados (id),
    CONSTRAINT chk_proyectos_fecha_fin_after_inicio CHECK (fecha_fin >= fecha_inicio)
);

