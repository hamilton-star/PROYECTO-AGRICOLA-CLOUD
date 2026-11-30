/**
 * Configuración centralizada de la conexión PostgreSQL.
 *
 * Funciona igual con la base de datos local de Docker Compose y con
 * Amazon RDS for PostgreSQL: lo único que cambia son las variables de entorno.
 *
 * Variables soportadas (ver docs/AMAZON_RDS.md):
 *   DB_HOST, DB_PORT, DB_NAME, DB_USER, DB_PASSWORD (obligatoria)
 *   DB_SSL                       true | false (por defecto false)
 *   DB_SSL_REJECT_UNAUTHORIZED   true | false (por defecto true)
 *   DB_SSL_CA_PATH               ruta al bundle de CA de RDS (global-bundle.pem)
 *   DB_POOL_MIN, DB_POOL_MAX
 *   DB_POOL_IDLE_TIMEOUT_MS, DB_CONNECTION_TIMEOUT_MS, DB_STATEMENT_TIMEOUT_MS
 *   DB_APPLICATION_NAME
 *
 * Este archivo es idéntico en todos los microservicios a propósito: cada servicio
 * se construye y despliega de forma independiente, sin librerías compartidas.
 */
const fs = require('fs');
const { Pool } = require('pg');

class DatabaseConfigError extends Error {
  constructor(message) {
    super(message);
    this.name = 'DatabaseConfigError';
  }
}

const TRUE_VALUES = ['true', '1', 'yes', 'si', 'sí', 'on'];
const FALSE_VALUES = ['false', '0', 'no', 'off', ''];

function parseBoolean(value, defaultValue, name) {
  if (value === undefined || value === null) return defaultValue;
  const normalized = String(value).trim().toLowerCase();
  if (TRUE_VALUES.includes(normalized)) return true;
  if (FALSE_VALUES.includes(normalized)) return false;
  throw new DatabaseConfigError(`${name} debe ser true o false`);
}

function parseInteger(value, defaultValue, name, { min = 0, max = Number.MAX_SAFE_INTEGER } = {}) {
  if (value === undefined || value === null || String(value).trim() === '') return defaultValue;
  const parsed = Number(value);
  if (!Number.isInteger(parsed) || parsed < min || parsed > max) {
    throw new DatabaseConfigError(`${name} debe ser un entero entre ${min} y ${max}`);
  }
  return parsed;
}

function pick(env, name, fallback) {
  const value = env[name];
  return value === undefined || String(value).trim() === '' ? fallback : String(value).trim();
}

/**
 * Construye la configuración de pg.Pool a partir de las variables de entorno.
 * Lanza DatabaseConfigError si falta algo obligatorio o hay valores inválidos.
 * Los mensajes de error nunca incluyen valores de credenciales.
 */
function buildDbConfig(env = process.env, defaults = {}) {
  const host = pick(env, 'DB_HOST', defaults.host || 'localhost');
  const database = pick(env, 'DB_NAME', defaults.database);
  const user = pick(env, 'DB_USER', defaults.user);
  const password = env.DB_PASSWORD;

  const missing = [];
  if (!database) missing.push('DB_NAME');
  if (!user) missing.push('DB_USER');
  if (password === undefined || password === '') missing.push('DB_PASSWORD');
  if (missing.length > 0) {
    throw new DatabaseConfigError(`Faltan variables de entorno de base de datos: ${missing.join(', ')}`);
  }

  const port = parseInteger(env.DB_PORT, 5432, 'DB_PORT', { min: 1, max: 65535 });
  const poolMin = parseInteger(env.DB_POOL_MIN, 0, 'DB_POOL_MIN', { min: 0, max: 100 });
  const poolMax = parseInteger(env.DB_POOL_MAX, 10, 'DB_POOL_MAX', { min: 1, max: 100 });
  if (poolMin > poolMax) {
    throw new DatabaseConfigError('DB_POOL_MIN no puede ser mayor que DB_POOL_MAX');
  }

  const config = {
    host,
    port,
    database,
    user,
    password,
    min: poolMin,
    max: poolMax,
    idleTimeoutMillis: parseInteger(env.DB_POOL_IDLE_TIMEOUT_MS, 30000, 'DB_POOL_IDLE_TIMEOUT_MS'),
    connectionTimeoutMillis: parseInteger(env.DB_CONNECTION_TIMEOUT_MS, 5000, 'DB_CONNECTION_TIMEOUT_MS'),
    statement_timeout: parseInteger(env.DB_STATEMENT_TIMEOUT_MS, 15000, 'DB_STATEMENT_TIMEOUT_MS'),
    application_name: pick(env, 'DB_APPLICATION_NAME', defaults.applicationName || 'microservicio'),
    ssl: false
  };

  const sslEnabled = parseBoolean(env.DB_SSL, false, 'DB_SSL');
  if (sslEnabled) {
    const rejectUnauthorized = parseBoolean(env.DB_SSL_REJECT_UNAUTHORIZED, true, 'DB_SSL_REJECT_UNAUTHORIZED');
    const ssl = { rejectUnauthorized };
    const caPath = pick(env, 'DB_SSL_CA_PATH', undefined);
    if (caPath) {
      try {
        ssl.ca = fs.readFileSync(caPath, 'utf8');
      } catch (err) {
        throw new DatabaseConfigError(`No se pudo leer el certificado CA indicado en DB_SSL_CA_PATH (${err.code || err.message})`);
      }
    }
    config.ssl = ssl;
  }

  return config;
}

/** Descripción apta para logs: nunca incluye la contraseña. */
function describeDbConfig(config) {
  let sslMode = 'desactivado';
  if (config.ssl) {
    sslMode = config.ssl.rejectUnauthorized === false
      ? 'activado (SIN verificar certificado)'
      : `activado (verificando certificado${config.ssl.ca ? ' con CA propia' : ''})`;
  }
  return `host=${config.host} puerto=${config.port} bd=${config.database} usuario=${config.user} ssl=${sslMode} pool=${config.min}-${config.max}`;
}

function warnAboutConfig(config, logger = console) {
  if (config.ssl && config.ssl.rejectUnauthorized === false) {
    logger.warn('[db] DB_SSL_REJECT_UNAUTHORIZED=false: el certificado del servidor no se valida. No usar en producción.');
  }
  if (config.ssl && config.ssl.rejectUnauthorized !== false && !config.ssl.ca) {
    logger.warn('[db] DB_SSL=true sin DB_SSL_CA_PATH: Amazon RDS requiere el bundle de CA de AWS para validar el certificado.');
  }
}

/**
 * Crea el pool de conexiones. Registra un manejador de errores para clientes
 * inactivos (por ejemplo, un failover o reinicio de RDS) y evita que el proceso
 * termine por un evento 'error' no manejado.
 */
function createPool(config, logger = console) {
  warnAboutConfig(config, logger);
  const pool = new Pool(config);
  pool.on('error', (err) => {
    logger.error(`[db] Error en un cliente inactivo del pool: ${err.code || ''} ${err.message}`.trim());
  });
  return pool;
}

const wait = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/**
 * Comprueba la conectividad con SELECT 1, con reintentos.
 * Devuelve true/false; no lanza excepciones.
 */
async function verifyConnection(pool, { retries = 5, delayMs = 2000, logger = console, description = '' } = {}) {
  for (let attempt = 1; attempt <= retries; attempt += 1) {
    try {
      await pool.query('SELECT 1');
      logger.log(`[db] Conexión verificada ${description}`.trim());
      return true;
    } catch (err) {
      logger.error(`[db] Intento ${attempt}/${retries} de conexión fallido: ${err.code || ''} ${err.message}`.trim());
      if (attempt < retries) await wait(delayMs);
    }
  }
  return false;
}

/** Cierra el pool una sola vez, aunque se llame varias veces. */
async function closePool(pool, logger = console) {
  if (!pool || pool.ended || pool.ending) return;
  try {
    await pool.end();
    logger.log('[db] Pool de conexiones cerrado');
  } catch (err) {
    logger.error(`[db] Error al cerrar el pool: ${err.message}`);
  }
}

module.exports = {
  DatabaseConfigError,
  buildDbConfig,
  describeDbConfig,
  createPool,
  verifyConnection,
  closePool
};
