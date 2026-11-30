require('dotenv').config();
const app = require('./app');
const pool = require('./db');
const { describeDbConfig, verifyConnection, closePool } = require('./config/database');

const PORT = process.env.PORT || 3004;

const server = app.listen(PORT, () => {
  console.log(`Servicio de Productores ejecutándose en http://localhost:${PORT}`);
  verifyConnection(pool, { description: `(${describeDbConfig(pool.options)})` }).then((ok) => {
    if (!ok) {
      console.error('[db] No se pudo verificar la conexión a la base de datos; se reintentará en cada petición.');
    }
  });
});

// Cierre controlado: deja de aceptar peticiones y libera las conexiones del pool.
let cerrando = false;
function shutdown(signal) {
  if (cerrando) return;
  cerrando = true;
  console.log(`Señal ${signal} recibida: cerrando servidor HTTP y conexiones a la base de datos...`);
  const forzarSalida = setTimeout(() => process.exit(1), 10000);
  forzarSalida.unref();
  server.close(async () => {
    await closePool(pool);
    process.exit(0);
  });
  if (typeof server.closeIdleConnections === 'function') server.closeIdleConnections();
}

process.on('SIGTERM', () => shutdown('SIGTERM'));
process.on('SIGINT', () => shutdown('SIGINT'));
