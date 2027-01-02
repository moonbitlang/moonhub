// The deploy image already has the PostgreSQL client and its TLS configuration.
// Preserve bigint IDs in the inventory by passing PostgreSQL's JSON through verbatim.
const { readFileSync, writeSync } = require('node:fs');
const { join } = require('node:path');
const { Query } = require('pg');
const { openPostgres, SUPPORTED_SCHEMA_VERSIONS } = require('./postgres-client.cjs');
const supportedSchemas = SUPPORTED_SCHEMA_VERSIONS || ['84', '85', '86', '87', '88', '89', '90', '91', '92', '93', '94', '95', '96', '97', '98', '99', '100', '101', '102', '103', '104', '105', '106', '107', '108'];

async function main() {
  const db = await openPostgres(process.env.MOONHUB_POSTGRES_CONFIG, {
    statementTimeout: Number(process.argv[2]) * 1000,
  });
  try {
    const marker = await db.query("SELECT to_regclass('moonhub_schema') AS marker");
    if (!marker.rows[0].marker) {
      console.log('null');
      return;
    }
    const { rows } = await db.query(`
      SELECT version, current_database() AS database, current_schema() AS schema,
             'moonhub_schema'::regclass::oid AS marker FROM moonhub_schema
    `);
    if (rows.length !== 1 || !supportedSchemas.includes(rows[0].version)) {
      throw new Error('Unsupported MoonHub schema');
    }
    writeSync(1, JSON.stringify(rows[0]) + '\n');
    if (['88', '89', '90', '91', '92', '93', '94', '95', '96', '97', '98', '99', '100', '101', '102', '103', '104', '105', '106', '107', '108'].includes(rows[0].version)) return;
    if (['84', '85'].includes(rows[0].version)) {
      const sql = readFileSync(join(__dirname, '../db/postgres/preflight-85-to-86.sql'), 'utf8');
      const [counts] = (await db.query(sql)).rows;
      if (Object.values(counts).some(count => count !== '0')) {
        console.error('Repair ownership before upgrading', counts);
        throw new Error('Inconsistent ownership');
      }
    }
    const text = readFileSync(join(__dirname, '../db/postgres/preflight-87-to-88.sql'), 'utf8');
    await new Promise((resolve, reject) => {
      const query = new Query({ text, rowMode: 'array', types: { getTypeParser: () => value => value } });
      query.on('row', ([line]) => writeSync(1, line + '\n'));
      query.on('error', reject);
      query.on('end', resolve);
      db.query(query);
    });
  } finally {
    await db.end();
  }
}

main().catch(error => {
  console.error('PR migration inventory failed', error.code || error.name);
  process.exitCode = 1;
});
