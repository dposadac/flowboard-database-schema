-- db/scripts/00010_seed_usuarios.sql
-- Datos maestros de la tabla USUARIOS (entidad "Estado" del diagrama).
-- Idempotente: ON CONFLICT evita duplicar filas si el script se ejecuta mas de una vez.

INSERT INTO usuarios (nombre, correo, contrasena)
VALUES
    (
        'Daniel Posada',
        'daniel.posada@flowboard.test',
        '$2a$12$/kaPbVHfpqrKeS41N65yT.19QukRysd14r0DKmfhNc1ua6lKY6Mgq'
    ),
    (
        'Willy Carreño',
        'willy.carreno@flowboard.test',
        '$2a$12$9wbOATSq.idprPArYbaj7e8/KIke5ie.BPGFSwXrTXYukeuIzcLxS'
    )
ON CONFLICT (correo) DO NOTHING;
