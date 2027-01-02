const { readFileSync } = require('node:fs');
const { Client } = require('pg');

const SUPPORTED_SCHEMA_VERSIONS = Object.freeze(['84', '85', '86', '87', '88', '89', '90', '91', '92', '93', '94', '95', '96', '97', '98', '99', '100', '101', '102', '103', '104', '105', '106', '107', '108']);

async function requireSupportedSchema(db, versions = SUPPORTED_SCHEMA_VERSIONS) {
  const { rows } = await db.query('SELECT version::text FROM moonhub_schema');
  if (rows.length !== 1 || !versions.includes(rows[0].version)) {
    throw new Error('Unsupported database version');
  }
  return rows[0].version;
}

async function openPostgres(configPath, { statementTimeout = 15000 } = {}) {
  if (!configPath) throw new Error('MOONHUB_POSTGRES_CONFIG is required');
  const config = JSON.parse(readFileSync(configPath, 'utf8'));
  if (config.schema != null && (typeof config.schema !== 'string' || !/^[a-z_][a-z0-9_]{0,62}$/.test(config.schema))) {
    throw new Error('Invalid PostgreSQL schema name');
  }
  const client = new Client({
    options: config.schema ? '-c search_path=' + config.schema : undefined,
    host: config.host,
    port: config.port ?? 5432,
    user: config.user,
    database: config.database,
    password: config.password,
    ssl: config.tls === false ? false : {
      rejectUnauthorized: true,
      ca: config.root_certificate ? readFileSync(config.root_certificate) : undefined,
    },
    connectionTimeoutMillis: 5000,
    statement_timeout: statementTimeout,
    application_name: 'moonhub-deploy',
  });
  try {
    await client.connect();
  } catch (error) {
    await client.end();
    throw error;
  }
  return client;
}

module.exports = { openPostgres, SUPPORTED_SCHEMA_VERSIONS, requireSupportedSchema };
