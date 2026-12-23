// Deployment owns the Web host, so no administrator token is needed here.
const fs = require('node:fs');
const config = process.env.MOONHUB_POSTGRES_CONFIG;
const { openPostgres } = require(require('node:path').resolve(__dirname,
  process.argv[1] === '-' ? 'deploy/postgres-client.cjs' : 'postgres-client.cjs'));
async function main() {
  let db;
  try {
    const [operation, argument, dockerName, dockerId] = process.argv.slice(2);
    db = await openPostgres(config);
    await db.query('BEGIN ISOLATION LEVEL READ COMMITTED');
    await db.query("SET LOCAL lock_timeout = '2min'");
    await db.query("SET LOCAL statement_timeout = '150s'");
    const schema = (await db.query('SELECT version::text FROM moonhub_schema')).rows;
    if (schema.length !== 1 || !['83', '84'].includes(schema[0].version)) throw new Error('Unsupported database version');
    if (schema[0].version === '83') {
      await db.query('SELECT pg_advisory_xact_lock(6430126808)');
    } else {
      await db.query("SELECT pg_advisory_xact_lock(hashtextextended(current_schema() || ':provider-set', 0))");
      await db.query('SELECT id FROM pipeline_provider WHERE NOT revoked ORDER BY id FOR UPDATE');
    }
    if (operation === 'pause' || operation === 'pause-all') {
      if (operation === 'pause-all' && (dockerName !== undefined || dockerId !== undefined)) {
        const docker = (await db.query(
          "SELECT id FROM pipeline_provider WHERE name=$1 AND mode='docker' AND NOT revoked FOR UPDATE", [dockerName]
        )).rows[0];
        if (!docker || !dockerName || String(docker.id) !== dockerId) {
          throw new Error('Docker provider identity changed after preflight; refusing pause-all');
        }
      }
      const query = 'SELECT id, name, paused, revoked, repository_scope FROM pipeline_provider WHERE name=$1 AND revoked=FALSE';
      const row = argument && (await db.query(query, [argument])).rows[0];
      if (row && (row.revoked || row.repository_scope !== 'all')) throw new Error('Production provider needs active all-repository authorization');
      const active = (await db.query("SELECT COUNT(*) AS count FROM pipeline_job_attempt WHERE status <> 'completed'")).rows[0].count;
      if (active !== '0') throw new Error(`${active} active attempts prevent production switch`);
      const queryAll = `SELECT id, name, paused FROM pipeline_provider WHERE revoked=FALSE ORDER BY id`;
      const providers = operation === 'pause-all' ? (await db.query(queryAll)).rows : row ? [row] : [];
      const states = providers.map(p => ({id:String(p.id), name:p.name, paused:Number(p.paused)}));
      const state = operation === 'pause-all' ? {providers:states} : states[0] || {id:null, name:argument};
      // Write the recovery journal before committing the pause. If interrupted,
      // restoring this state is safe whether or not the transaction committed.
      fs.writeSync(1, JSON.stringify(state) + String.fromCharCode(10));
      for (const provider of providers) await db.query(`UPDATE pipeline_provider SET paused=TRUE WHERE id=$1`, [provider.id]);
    } else if (operation === 'restore') {
      const state = JSON.parse(argument);
      // Accept legacy single-provider journals as well as a complete pause set.
      const states = state && Object.hasOwn(state, 'providers') ? state.providers : [state];
      if (!Array.isArray(states)) throw new Error('Invalid provider recovery state');
      const ids = new Set();
      for (const saved of states) {
        if (saved?.id === null && !Object.hasOwn(state, 'providers')) continue;
        if (!saved || typeof saved.id !== 'string' || !/^[1-9][0-9]*$/.test(saved.id) || ![0,1].includes(saved.paused) || typeof saved.name !== 'string' || ids.has(saved.id)) throw new Error('Invalid provider recovery state');
        ids.add(saved.id);
        const row = (await db.query('SELECT name, revoked FROM pipeline_provider WHERE id=$1', [BigInt(saved.id)])).rows[0];
        if (!row || row.name !== saved.name || row.revoked) throw new Error('Provider identity changed; refusing to restore pause state');
        await db.query('UPDATE pipeline_provider SET paused=$1 WHERE id=$2', [saved.paused === 1, BigInt(saved.id)]);
      }
    } else {
      throw new Error('Expected pause NAME, pause-all NAME or restore STATE');
    }
    await db.query('COMMIT');
  } catch (error) {
    try { await db?.query('ROLLBACK'); } catch {}
    console.error('Production provider state: ' + error.message);
    process.exitCode = 1;
  } finally { await db?.end(); }

}
main().catch(error => { console.error(error.message); process.exitCode = 1; });
