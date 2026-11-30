require('dotenv').config();
const { buildDbConfig, createPool } = require('./config/database');

// Configuración solo por variables de entorno (local: Docker Compose; nube: Amazon RDS).
// Los valores por defecto no son secretos; DB_PASSWORD es obligatoria.
const config = buildDbConfig(process.env, {
  database: 'productores_db',
  user: 'productores_user',
  applicationName: 'ms-productores'
});

// Un único pool por proceso: todos los módulos reutilizan esta instancia.
const pool = createPool(config);

module.exports = pool;
