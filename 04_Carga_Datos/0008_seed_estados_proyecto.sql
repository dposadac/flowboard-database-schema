-- db/scripts/0008_seed_estados.sql
-- Datos maestros de la tabla estados_proyecto (entidad "Estado" del diagrama).
-- Idempotente: ON CONFLICT evita duplicar filas si el script se ejecuta mas de una vez.

INSERT INTO estados (nombre, descripcion) VALUES
    ('Planificado', 'El proyecto fue creado pero aun no ha iniciado su ejecucion'),
    ('En progreso', 'El proyecto esta actualmente en ejecucion'),
    ('Completado',  'El proyecto finalizo todas sus tareas planificadas'),
    ( 'Cancelado',   'El proyecto fue detenido antes de su finalizacion prevista')
ON CONFLICT (id) DO NOTHING;
