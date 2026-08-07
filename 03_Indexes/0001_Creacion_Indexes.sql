CREATE INDEX IF NOT EXISTS idx_proyectos_nombre_lower ON proyectos (lower(nombre));
CREATE INDEX IF NOT EXISTS idx_proyectos_estado_id ON proyectos (estado_id);
CREATE INDEX IF NOT EXISTS idx_columnas_proyecto_id_orden ON columnas (proyecto_id, orden);
CREATE INDEX IF NOT EXISTS idx_tareas_columna_id_orden ON tareas (columna_id, orden);
CREATE INDEX IF NOT EXISTS idx_tareas_usuario_id ON tareas (usuario_id);
CREATE INDEX IF NOT EXISTS idx_tareas_prioridad_id ON tareas (prioridad_id);
