// Stream this file over stdin to both images. Each must resolve its own client
// and its own runtime configuration, including the client's search_path rules.
const { createHash } = require('node:crypto');
const { openPostgres, SUPPORTED_SCHEMA_VERSIONS } = require('./deploy/postgres-client.cjs');
const supportedSchemas = SUPPORTED_SCHEMA_VERSIONS || ['84', '85', '86', '87', '88', '89', '90', '91', '92', '93', '94', '95', '96', '97', '98', '99', '100', '101', '102', '103', '104', '105', '106', '107', '108'];

async function main() {
  const db = await openPostgres(process.env.MOONHUB_POSTGRES_CONFIG);
  try {
    await db.query('BEGIN ISOLATION LEVEL READ COMMITTED READ ONLY');
    const { rows } = await db.query(`
      SELECT current_database() AS database, current_schema() AS schema,
             version, 'moonhub_schema'::regclass::oid AS version_table,
             (SELECT min(id) FROM "user") AS first_user,
             (SELECT min(id) FROM repository) AS first_repo
      FROM moonhub_schema
      WHERE current_setting('server_version_num')::int >= 160000
        AND to_regclass(format('%I.moonhub_schema', current_schema())) = 'moonhub_schema'::regclass
    `);
    if (rows.length !== 1 || !supportedSchemas.includes(rows[0].version)) {
      throw new Error('Missing or unsupported schema version');
    }
    await db.query('COMMIT');
    // Keep connection details and site identifiers out of the deployment log.
    const identity = [db.host, db.port, rows[0]];
    const digest = createHash('sha256').update(JSON.stringify(identity)).digest('hex');
    console.log(digest);
  } finally {
    await db.end();
  }
}

main().catch(() => {
  console.error('Cannot verify an existing MoonHub PostgreSQL schema. Check the database, search path and version.');
  process.exitCode = 1;
});
