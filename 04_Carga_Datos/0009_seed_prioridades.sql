-- db/scripts/0009_seed_prioridades.sql
-- Datos maestros de la tabla prioridades (entidad "Prioridad" del diagrama).
-- Idempotente: ON CONFLICT evita duplicar filas si el script se ejecuta mas de una vez.

INSERT INTO prioridades (nombre, descripcion) VALUES
    ('Baja',    'Tarea sin urgencia, puede atenderse cuando haya disponibilidad'),
    ('Media',   'Tarea con urgencia moderada, se atiende en el flujo normal'),
    ('Alta',    'Tarea urgente, requiere atencion prioritaria'),
    ('Urgente', 'Tarea critica, requiere atencion inmediata')
ON CONFLICT (id) DO NOTHING;
