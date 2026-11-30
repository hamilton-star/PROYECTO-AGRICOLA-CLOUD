-- =============================================================================
-- Bootstrap de Amazon RDS for PostgreSQL: una base de datos y un usuario por
-- microservicio (patrón database-per-service dentro de una sola instancia).
--
-- Ejecutar con el usuario maestro de RDS, conectado a la base "postgres":
--   psql "host=<endpoint> port=5432 dbname=postgres user=<maestro> sslmode=verify-full sslrootcert=global-bundle.pem" \
--        -f infra/rds/sql/01_bases_y_usuarios.sql
--
-- Las contraseñas NO están en este archivo: se leen de variables de entorno con
-- \getenv (requiere cliente psql 15 o superior). Variables necesarias:
--   USUARIOS_DB_PASSWORD, PRODUCTORES_DB_PASSWORD, COMPRADORES_DB_PASSWORD,
--   PRODUCTOS_DB_PASSWORD, PEDIDOS_DB_PASSWORD, NOTIFICACIONES_DB_PASSWORD
--
-- Es idempotente: puede ejecutarse varias veces (también sirve para rotar
-- contraseñas, porque siempre ejecuta ALTER ROLE ... PASSWORD).
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on

\getenv pw_usuarios USUARIOS_DB_PASSWORD
\getenv pw_productores PRODUCTORES_DB_PASSWORD
\getenv pw_compradores COMPRADORES_DB_PASSWORD
\getenv pw_productos PRODUCTOS_DB_PASSWORD
\getenv pw_pedidos PEDIDOS_DB_PASSWORD
\getenv pw_notificaciones NOTIFICACIONES_DB_PASSWORD

-- Falla si falta alguna contraseña o es demasiado corta (sin mostrar su valor).
\if :{?pw_usuarios} \else \echo 'ERROR: falta USUARIOS_DB_PASSWORD' \\ SELECT 'abortando'::int; \endif
\if :{?pw_productores} \else \echo 'ERROR: falta PRODUCTORES_DB_PASSWORD' \\ SELECT 'abortando'::int; \endif
\if :{?pw_compradores} \else \echo 'ERROR: falta COMPRADORES_DB_PASSWORD' \\ SELECT 'abortando'::int; \endif
\if :{?pw_productos} \else \echo 'ERROR: falta PRODUCTOS_DB_PASSWORD' \\ SELECT 'abortando'::int; \endif
\if :{?pw_pedidos} \else \echo 'ERROR: falta PEDIDOS_DB_PASSWORD' \\ SELECT 'abortando'::int; \endif
\if :{?pw_notificaciones} \else \echo 'ERROR: falta NOTIFICACIONES_DB_PASSWORD' \\ SELECT 'abortando'::int; \endif

SELECT (length(:'pw_usuarios') >= 16 AND length(:'pw_productores') >= 16
        AND length(:'pw_compradores') >= 16 AND length(:'pw_productos') >= 16
        AND length(:'pw_pedidos') >= 16 AND length(:'pw_notificaciones') >= 16) AS passwords_ok \gset
\if :passwords_ok
\else
  \echo 'ERROR: faltan variables *_DB_PASSWORD o tienen menos de 16 caracteres.'
  SELECT 'abortando'::int;
\endif

CREATE TEMP TABLE servicios_bd (rol text, bd text, pw text);
INSERT INTO servicios_bd VALUES
  ('usuarios_user',       'usuarios_db',       :'pw_usuarios'),
  ('productores_user',    'productores_db',    :'pw_productores'),
  ('compradores_user',    'compradores_db',    :'pw_compradores'),
  ('productos_user',      'productos_db',      :'pw_productos'),
  ('pedidos_user',        'pedidos_db',        :'pw_pedidos'),
  ('notificaciones_user', 'notificaciones_db', :'pw_notificaciones');

-- 1. Roles de aplicación: solo LOGIN, sin privilegios administrativos,
--    con límite de conexiones para que un servicio no agote la instancia.
SELECT format('CREATE ROLE %I LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION CONNECTION LIMIT 20', rol)
FROM servicios_bd s WHERE NOT EXISTS (SELECT 1 FROM pg_roles r WHERE r.rolname = s.rol) \gexec

SELECT format('ALTER ROLE %I WITH PASSWORD %L', rol, pw) FROM servicios_bd \gexec

-- En PostgreSQL 16 el usuario maestro necesita pertenecer al rol para crear
-- una base de datos cuyo propietario sea ese rol.
SELECT format('GRANT %I TO CURRENT_USER', rol) FROM servicios_bd WHERE NOT pg_has_role(current_user, rol, 'SET') \gexec

-- 2. Una base de datos por microservicio, propiedad de su rol.
SELECT format('CREATE DATABASE %I OWNER %I ENCODING ''UTF8''', bd, rol)
FROM servicios_bd s WHERE NOT EXISTS (SELECT 1 FROM pg_database d WHERE d.datname = s.bd) \gexec

-- 3. Aislamiento: ningún otro rol puede conectarse a la base de otro servicio.
SELECT format('REVOKE ALL ON DATABASE %I FROM PUBLIC', bd) FROM servicios_bd \gexec
SELECT format('GRANT CONNECT, TEMPORARY ON DATABASE %I TO %I', bd, rol) FROM servicios_bd \gexec

\unset pw_usuarios
\unset pw_productores
\unset pw_compradores
\unset pw_productos
\unset pw_pedidos
\unset pw_notificaciones
DROP TABLE servicios_bd;

\set QUIET off
\echo 'Bases de datos y usuarios de los microservicios listos.'
