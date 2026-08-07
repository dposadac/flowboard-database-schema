-- db/scripts/0003_create_prioridades.sql
-- Corresponde a la entidad "Prioridad" del diagrama. Solo DDL; los datos maestros se
-- insertan en un script de seed separado (0009_seed_prioridades.sql).

CREATE TABLE IF NOT EXISTS prioridades (
    id           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    nombre       VARCHAR(50) NOT NULL,
    descripcion  TEXT,
    CONSTRAINT uq_prioridades_nombre UNIQUE (nombre)
);
