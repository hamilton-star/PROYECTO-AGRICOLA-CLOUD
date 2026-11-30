/**
 * Pruebas del módulo de conexión a PostgreSQL (local o Amazon RDS).
 * - Bloque "configuración": pruebas unitarias, no necesitan base de datos.
 * - Bloque "integración": usan las mismas variables DB_* que el servicio.
 */
const fs = require('fs');
const os = require('os');
const path = require('path');
const {
  DatabaseConfigError,
  buildDbConfig,
  describeDbConfig,
  createPool,
  verifyConnection,
  closePool
} = require('../src/config/database');

const silentLogger = { log: () => {}, warn: () => {}, error: () => {} };
const baseEnv = { DB_HOST: 'db.example.internal', DB_NAME: 'app_db', DB_USER: 'app_user', DB_PASSWORD: 'S3creto-no-loguear' };

describe('Módulo de base de datos - configuración', () => {
  test('exige DB_PASSWORD y no expone valores en el mensaje de error', () => {
    const env = { ...baseEnv, DB_PASSWORD: undefined };
    expect(() => buildDbConfig(env)).toThrow(DatabaseConfigError);
    expect(() => buildDbConfig(env)).toThrow(/DB_PASSWORD/);
    try {
      buildDbConfig(env);
    } catch (err) {
      expect(err.message).not.toContain('app_user');
      expect(err.message).not.toContain('db.example.internal');
    }
  });

  test('aplica valores por defecto seguros para pool y SSL', () => {
    const config = buildDbConfig(baseEnv);
    expect(config.port).toBe(5432);
    expect(config.min).toBe(0);
    expect(config.max).toBe(10);
    expect(config.ssl).toBe(false);
    expect(config.connectionTimeoutMillis).toBeGreaterThan(0);
  });

  test('lee el tamaño del pool y valida rangos', () => {
    const config = buildDbConfig({ ...baseEnv, DB_POOL_MIN: '2', DB_POOL_MAX: '5', DB_PORT: '6543' });
    expect(config.min).toBe(2);
    expect(config.max).toBe(5);
    expect(config.port).toBe(6543);
    expect(() => buildDbConfig({ ...baseEnv, DB_POOL_MIN: '6', DB_POOL_MAX: '5' })).toThrow(DatabaseConfigError);
    expect(() => buildDbConfig({ ...baseEnv, DB_PORT: 'abc' })).toThrow(DatabaseConfigError);
    expect(() => buildDbConfig({ ...baseEnv, DB_POOL_MAX: '0' })).toThrow(DatabaseConfigError);
  });

  test('DB_SSL=true valida el certificado por defecto y carga la CA indicada', () => {
    const caFile = path.join(os.tmpdir(), `ca-test-${process.pid}.pem`);
    fs.writeFileSync(caFile, '-----BEGIN CERTIFICATE-----\nPRUEBA\n-----END CERTIFICATE-----\n');
    try {
      const config = buildDbConfig({ ...baseEnv, DB_SSL: 'true', DB_SSL_CA_PATH: caFile });
      expect(config.ssl.rejectUnauthorized).toBe(true);
      expect(config.ssl.ca).toContain('PRUEBA');
    } finally {
      fs.unlinkSync(caFile);
    }
  });

  test('falla con un error claro si la CA no existe o DB_SSL es inválido', () => {
    expect(() => buildDbConfig({ ...baseEnv, DB_SSL: 'true', DB_SSL_CA_PATH: '/no/existe.pem' })).toThrow(/DB_SSL_CA_PATH/);
    expect(() => buildDbConfig({ ...baseEnv, DB_SSL: 'quizas' })).toThrow(DatabaseConfigError);
  });

  test('la descripción para logs nunca incluye la contraseña', () => {
    const description = describeDbConfig(buildDbConfig({ ...baseEnv, DB_SSL: 'true' }));
    expect(description).not.toContain(baseEnv.DB_PASSWORD);
    expect(description).toContain('db.example.internal');
    expect(description).toContain('ssl=activado');
  });
});

describe('Módulo de base de datos - integración', () => {
  const pool = require('../src/db');
  const dbDefaults = { database: pool.options.database, user: pool.options.user };

  afterAll(async () => {
    await closePool(pool, silentLogger);
  });

  test('el pool del servicio conecta y ejecuta consultas', async () => {
    const result = await pool.query('SELECT current_database() AS bd, 1 + 1 AS suma');
    expect(result.rows[0].suma).toBe(2);
    expect(result.rows[0].bd).toBe(pool.options.database);
  });

  test('inserta y recupera registros con consultas parametrizadas', async () => {
    const client = await pool.connect();
    try {
      await client.query('CREATE TEMP TABLE prueba_conexion (id SERIAL PRIMARY KEY, valor TEXT NOT NULL)');
      const malicioso = "x'); DROP TABLE prueba_conexion; --";
      const insert = await client.query('INSERT INTO prueba_conexion (valor) VALUES ($1), ($2) RETURNING id', ['papa nativa', malicioso]);
      expect(insert.rowCount).toBe(2);

      const select = await client.query('SELECT valor FROM prueba_conexion WHERE id = $1', [insert.rows[1].id]);
      expect(select.rows[0].valor).toBe(malicioso);

      const count = await client.query('SELECT COUNT(*)::int AS total FROM prueba_conexion');
      expect(count.rows[0].total).toBe(2);
    } finally {
      client.release();
    }
  });

  test('el pool respeta el máximo de conexiones y las reutiliza', async () => {
    const config = buildDbConfig({ ...process.env, DB_POOL_MAX: '2' }, dbDefaults);
    const smallPool = createPool(config, silentLogger);
    try {
      const results = await Promise.all(
        Array.from({ length: 6 }, (_, i) => smallPool.query('SELECT pg_sleep(0.05), $1::int AS n', [i]))
      );
      expect(results.map((r) => r.rows[0].n)).toEqual([0, 1, 2, 3, 4, 5]);
      expect(smallPool.totalCount).toBeLessThanOrEqual(2);
      expect(smallPool.waitingCount).toBe(0);
    } finally {
      await closePool(smallPool, silentLogger);
      await closePool(smallPool, silentLogger); // cierre idempotente
      expect(smallPool.ended).toBe(true);
    }
  });

  test('maneja errores de conexión sin detener el proceso', async () => {
    const config = buildDbConfig({ ...process.env, DB_HOST: '127.0.0.1', DB_PORT: '1', DB_CONNECTION_TIMEOUT_MS: '1000' }, dbDefaults);
    const badPool = createPool(config, silentLogger);
    try {
      await expect(badPool.query('SELECT 1')).rejects.toMatchObject({ code: 'ECONNREFUSED' });
      await expect(verifyConnection(badPool, { retries: 2, delayMs: 10, logger: silentLogger })).resolves.toBe(false);
    } finally {
      await closePool(badPool, silentLogger);
    }
  });

  test('verifyConnection confirma la conexión real', async () => {
    await expect(verifyConnection(pool, { retries: 1, logger: silentLogger })).resolves.toBe(true);
  });
});
