// Read-only deployment check, compatible with existing Node 24 runtime images.
const config = process.env.MOONHUB_POSTGRES_CONFIG;
const { openPostgres } = require(require('node:path').resolve(__dirname,
  process.argv[1] === '-' ? 'deploy/postgres-client.cjs' : 'postgres-client.cjs'));
async function main() {
  let db;
  try {
    const provider = process.argv[2];
    db = await openPostgres(config);
    const row = provider
      ? (await db.query("SELECT COUNT(*) AS count FROM pipeline_job_attempt a JOIN pipeline_provider p ON p.id = a.provider_id WHERE p.name = $1 AND p.revoked=FALSE AND a.status <> 'completed'", [provider])).rows[0]
      : (await db.query("SELECT COUNT(*) AS count FROM pipeline_job_attempt WHERE status <> 'completed'")).rows[0];
    console.log(row.count);
  } catch {
    console.error('Cannot determine active Pipeline attempts; refusing deployment.');
    process.exitCode = 1;
  } finally { await db?.end(); }

}
main().catch(error => { console.error(error.message); process.exitCode = 1; });
