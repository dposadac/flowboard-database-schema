-- db/scripts/0007_create_tareas.sql
-- Corresponde a la entidad "Tarea" del diagrama.
--
-- NOTA IMPORTANTE: la columna "orden" NO aparece en el diagrama original, pero se
-- agrega aqui porque es indispensable para el reordenamiento de tareas dentro de una
-- columna mediante arrastrar y soltar (requisito obligatorio con prueba unitaria
-- explicita del reto). Sin esta columna no hay forma de persistir el orden de las
-- tareas. Validar esta adicion contra el diagrama antes de aplicar el script.

CREATE TABLE IF NOT EXISTS tareas (
    id                   UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    titulo               VARCHAR(200) NOT NULL,
    descripcion          TEXT,
    prioridad_id         UUID NOT NULL,
    usuario_id           UUID NOT NULL, -- responsable de la tarea
    columna_id           UUID NOT NULL,
    orden                integer NOT NULL, -- ver NOTA arriba: agregado, no en el diagrama
    fecha_creacion       TIMESTAMPTZ NOT NULL DEFAULT now(),
    fecha_actualizacion  TIMESTAMPTZ NULL,
    CONSTRAINT fk_tareas_prioridad
        FOREIGN KEY (prioridad_id) REFERENCES prioridades (id),
    CONSTRAINT fk_tareas_usuario
        FOREIGN KEY (usuario_id) REFERENCES usuarios (id),
    CONSTRAINT fk_tareas_columna
        FOREIGN KEY (columna_id) REFERENCES columnas (id)
);

