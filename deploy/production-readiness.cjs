// Confirm claims are paused and no worker can carry active work across the switch.
const config = process.env.MOONHUB_POSTGRES_CONFIG;
const { openPostgres, SUPPORTED_SCHEMA_VERSIONS } = require(require('node:path').resolve(__dirname,
  process.argv[1] === '-' ? 'deploy/postgres-client.cjs' : 'postgres-client.cjs'));
const supportedSchemas = SUPPORTED_SCHEMA_VERSIONS || ['84', '85', '86', '87', '88', '89', '90', '91', '92', '93', '94', '95', '96', '97', '98', '99', '100', '101', '102', '103', '104', '105', '106', '107', '108'];
async function main() {
  let db;
  try {
    const argumentsList = process.argv.slice(2);
    const allowIdle = argumentsList.includes('--allow-idle-workers');
    const providerName = argumentsList.find(argument => argument !== '--allow-idle-workers');
    db = await openPostgres(config);
    await db.query('BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY');
    const schema = (await db.query('SELECT version::text FROM moonhub_schema')).rows;
    if (schema.length !== 1 || !supportedSchemas.includes(schema[0].version)) throw new Error('Unsupported database version');
    const active = (await db.query("SELECT COUNT(*) AS count FROM pipeline_job_attempt WHERE status <> 'completed'")).rows[0].count;
    if (active !== '0') throw new Error(`${active} active attempts prevent production switch`);
    const provider = providerName && (await db.query('SELECT * FROM pipeline_provider WHERE name=$1 AND revoked=FALSE', [providerName])).rows[0];
    if (provider && (provider.repository_scope !== 'all' || provider.revoked)) throw new Error('Production provider needs active all-repository authorization');
    if (allowIdle && providerName) {
      if (!provider || provider.mode !== 'asg' || !provider.paused) throw new Error('Production ASG provider must be paused before keeping idle workers');
      if (provider.config_revision !== provider.applied_revision) throw new Error('Production provider has unapplied configuration; drain workers before upgrading');
    }
    // Verify every provider has stopped accepting tasks before switching Web.
    const unpaused = (await db.query(`SELECT COUNT(*) AS count FROM pipeline_provider WHERE revoked=FALSE AND paused=FALSE`)).rows[0].count;
    if (unpaused !== '0') throw new Error(`${unpaused} providers still accepting tasks`);
    const workers = (await db.query("SELECT w.state, w.provider_id, w.applied_revision AS worker_applied_revision, p.paused, p.revoked, p.config_revision, p.applied_revision FROM pipeline_worker w LEFT JOIN pipeline_provider p ON p.id=w.provider_id WHERE w.state NOT IN ('drained','failed')")).rows;
    const unsafe = workers.filter(worker => {
      if (provider && worker.provider_id === provider.id) {
        return !allowIdle || worker.state === 'busy' ||
          (worker.state === 'ready' && worker.worker_applied_revision !== worker.config_revision);
      }
      // Other controllers are unchanged. Only a paused, fully configured idle
      // worker has acknowledged cleanup and can safely survive the Web switch.
      return (!provider && !allowIdle) || worker.state !== 'ready' || !worker.paused || worker.revoked ||
        worker.config_revision !== worker.applied_revision ||
        worker.worker_applied_revision !== worker.config_revision;
    }).length;
    if (unsafe) throw new Error(`${unsafe} workers still cleaning up or needing drain`);
    await db.query('COMMIT');
    console.log('No active attempts; all providers paused and remaining workers safe for the switch.');
  } catch (error) {
    try { await db?.query('ROLLBACK'); } catch {}
    console.error('Production upgrade refused: ' + error.message);
    process.exitCode = 1;
  } finally { await db?.end(); }

}
main().catch(error => { console.error(error.message); process.exitCode = 1; });
