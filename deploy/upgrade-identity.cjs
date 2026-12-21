// Stream this file over stdin to both images. Each must resolve its own client
// and its own runtime configuration, including the client's search_path rules.
const { createHash } = require('node:crypto');
const { openPostgres } = require('./deploy/postgres-client.cjs');

async function main() {
  const db = await openPostgres(process.env.MOONHUB_POSTGRES_CONFIG);
  try {
    await db.query('BEGIN ISOLATION LEVEL READ COMMITTED READ ONLY');
    // Take a fresh statement snapshot after acquiring the application's write lock.
    if (process.env.MOONHUB_VERIFY_STOPPED === '1') {
      const lock = await db.query('SELECT pg_try_advisory_xact_lock(6430126808) AS acquired');
      if (!lock.rows[0].acquired) throw new Error('Database busy');
    }
    const { rows } = await db.query(`
      SELECT current_database() AS database, current_schema() AS schema,
             version, 'moonhub_schema'::regclass::oid AS version_table,
             (SELECT min(id) FROM "user") AS first_user,
             (SELECT min(id) FROM repository) AS first_repo
      FROM moonhub_schema
      WHERE current_setting('server_version_num')::int >= 160000
        AND to_regclass(format('%I.moonhub_schema', current_schema())) = 'moonhub_schema'::regclass
    `);
    if (rows.length !== 1 || !Number.isInteger(Number(rows[0].version)) ||
        Number(rows[0].version) < 80 || Number(rows[0].version) > 81) {
      throw new Error('Missing or unsupported schema version');
    }
    await db.query('COMMIT');
    // Keep connection details and site identifiers out of the deployment log.
    const { version, ...site } = rows[0];
    const identity = [db.host, db.port, site];
    const digest = createHash('sha256').update(JSON.stringify(identity)).digest('hex');
    console.log(`${version}:${digest}`);
  } finally {
    await db.end();
  }
}

main().catch(() => {
  console.error('Cannot verify an existing MoonHub PostgreSQL schema. Check the database, search path and version.');
  process.exitCode = 1;
});
