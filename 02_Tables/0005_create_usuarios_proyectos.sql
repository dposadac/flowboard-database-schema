-- db/scripts/0005_create_usuarios_proyectos.sql
-- Corresponde a la entidad "Usuario_Proyecto" del diagrama: tabla de union para la
-- relacion muchos-a-muchos entre usuarios y proyectos (miembros de un proyecto).
-- Clave primaria compuesta, tal como se ve en el diagrama (sin id propio).

CREATE TABLE IF NOT EXISTS usuarios_proyectos (
    usuario_id   UUID NOT NULL,
    proyecto_id  UUID NOT NULL,
    CONSTRAINT pk_usuarios_proyectos PRIMARY KEY (usuario_id, proyecto_id),
    CONSTRAINT fk_usuarios_proyectos_usuario
        FOREIGN KEY (usuario_id) REFERENCES usuarios (id) ON DELETE CASCADE,
    CONSTRAINT fk_usuarios_proyectos_proyecto
        FOREIGN KEY (proyecto_id) REFERENCES proyectos (id) ON DELETE CASCADE
);
