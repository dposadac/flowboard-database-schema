-- db/scripts/0002_create_estados_proyecto.sql
-- Corresponde a la entidad "Estado" del diagrama. Solo DDL; los datos maestros se
-- insertan en un script de seed separado (0008_seed_estados_proyecto.sql).

CREATE TABLE IF NOT EXISTS estados (
    id           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    nombre       VARCHAR(50) NOT NULL,
    descripcion  TEXT,
    CONSTRAINT uq_estados_proyecto_nombre UNIQUE (nombre)
);