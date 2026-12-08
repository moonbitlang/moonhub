// Read-only deployment check, compatible with existing Node 24 runtime images.
const { DatabaseSync } = require('node:sqlite');
const config = process.env.MOONHUB_POSTGRES_CONFIG;
const postgres = config && require(require('node:path').resolve(__dirname,
  process.argv[1] === '-' ? 'deploy/postgres-client.cjs' : 'postgres-client.cjs'));
async function main() {
  let db;
  try {
    const provider = process.argv[2];
    db = postgres ? await postgres.openDeploymentPostgres(config, true)
      : new DatabaseSync(process.env.DB_PATH || '/data/moonhub.db', { readOnly: true, timeout: 5000 });
    const row = provider
      ? await db.prepare("SELECT COUNT(*) AS count FROM pipeline_job_attempt a JOIN pipeline_provider p ON p.id = a.provider_id WHERE p.name = ? AND a.status <> 'completed'").get(provider)
      : await db.prepare("SELECT COUNT(*) AS count FROM pipeline_job_attempt WHERE status <> 'completed'").get();
    console.log(row.count);
  } catch {
    console.error('Cannot determine active Pipeline attempts; refusing deployment.');
    process.exitCode = 1;
  } finally { await db?.close(); }

}
main().catch(error => { console.error(error.message); process.exitCode = 1; });
