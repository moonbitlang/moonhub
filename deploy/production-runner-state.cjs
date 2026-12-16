// Invoked only by the root-owned deployment on the Web host.
const { DatabaseSync } = require('node:sqlite');
const { isDeepStrictEqual } = require('node:util');

async function runnerState(db, request) {
  const provider = async id => {
    const query = db.prepare(`SELECT id,name,mode,paused,config_json,config_revision,observed_revision,
      applied_revision,control_status,controller_until_ms FROM pipeline_provider WHERE id=? AND revoked=0`);
    query.setReadBigInts(true);
    const row = await query.get(BigInt(id));
    if (!row) throw new Error(`Missing release provider ${id}`);
    return {
      id: String(row.id), name: row.name, mode: row.mode, paused: Number(row.paused),
      config: JSON.parse(row.config_json), revision: String(row.config_revision),
      applied: String(row.config_revision) === String(row.applied_revision) &&
        String(row.config_revision) === String(row.observed_revision) && row.control_status === 'applied' &&
        Number(row.controller_until_ms) > Date.now(),
    };
  };
  if (request.operation === 'state') {
    const snapshots = [];
    for (const entry of request.providers) {
      const row = await provider(entry.id);
      const active = await db.prepare("SELECT COUNT(*) AS count FROM pipeline_job_attempt WHERE provider_id=? AND status<>'completed'").get(BigInt(entry.id));
      snapshots.push({ ...row, active: Number(active.count) });
    }
    return snapshots;
  }
  if (request.operation === 'release-targets') {
    const query = db.prepare("SELECT id,name,config_json FROM pipeline_provider WHERE revoked=0 AND paused=0 AND mode='asg'");
    query.setReadBigInts(true);
    const ids = new Set(request.providers.map(entry => entry.id));
    for (const row of await query.all()) {
      const mode = JSON.parse(row.config_json).execution_mode;
      if (['linux-ci', 'windows-vm'].includes(mode) && !ids.has(String(row.id))) {
        throw new Error(`Enabled ASG provider is missing from the release policy: ${row.name}`);
      }
    }
    const findGroup = db.prepare(`SELECT member.provider_id, p.mode, p.paused, p.revoked,
      CASE WHEN p.repository_scope='all' OR binding.repository_id IS NOT NULL THEN 1 ELSE 0 END AS authorized
      FROM pipeline_runner_group g
      JOIN pipeline_runner_group_repository grant_repo ON grant_repo.group_id=g.id
      JOIN repository repo ON repo.id=grant_repo.repository_id
      JOIN team t ON t.id=repo.team_id
      LEFT JOIN pipeline_runner_group_provider member ON member.group_id=g.id
      LEFT JOIN pipeline_provider p ON p.id=member.provider_id
      LEFT JOIN pipeline_provider_repository binding ON binding.provider_id=p.id AND binding.repository_id=repo.id
      WHERE g.name=? AND t.name_key=? AND repo.name=? AND repo.ready=1`);
    findGroup.setReadBigInts(true);
    for (const target of request.targets) {
      const members = await findGroup.all(target.group, request.owner, request.repo);
      const member = members[0];
      if (members.length !== 1 || String(member.provider_id) !== target.id) {
        throw new Error(`Canary group ${target.group} must grant the canary repository access to exactly provider ${target.id}`);
      }
      if (Number(member.revoked) || !Number(member.authorized) ||
          (!ids.has(target.id) && (member.mode !== 'docker' || Number(member.paused)))) {
        throw new Error(`Provider ${target.id} cannot accept the canary repository through ${target.group}`);
      }
    }
    return true;
  }
  if (request.operation === 'attempt') {
    const matches = await db.prepare(`SELECT a.provider_id,a.conclusion,w.worker_key,e.environment_json,
      CASE WHEN EXISTS (SELECT 1 FROM pipeline_step s WHERE s.attempt_id=a.id AND s.step_id='checkout' AND s.state='success')
            AND EXISTS (SELECT 1 FROM pipeline_step s WHERE s.attempt_id=a.id AND s.step_id='verify-head' AND s.state='success')
           THEN 1 ELSE 0 END AS checked_out
      FROM pipeline_run r JOIN pipeline_job j ON j.run_id=r.id
      JOIN pipeline_job_attempt a ON a.job_id=j.id LEFT JOIN pipeline_worker w ON w.id=a.worker_id
      LEFT JOIN pipeline_job_environment e ON e.job_id=j.id
      JOIN repository repo ON repo.id=r.repository_id JOIN team t ON t.id=repo.team_id
      WHERE t.name_key=? AND repo.name=? AND r.number=? AND j.job_key=? AND r.commit_sha=?`).all(
      request.owner, request.repo, BigInt(request.number), request.job, request.commit);
    if (matches.length !== 1) throw new Error('Expected exactly one canary attempt and runner binding');
    const row = matches[0];
    return { provider: String(row.provider_id), worker: row.worker_key, actual: row.conclusion, checked_out: Number(row.checked_out) === 1,
      environment: row.environment_json ? JSON.parse(row.environment_json) : null };
  }
  if (!['pause', 'change', 'resume'].includes(request.operation)) throw new Error('Invalid runner deployment operation');
  for (const entry of request.providers) {
    const row = await provider(entry.id);
    if (row.name !== entry.name || row.mode !== 'asg' || row.revision !== entry.revision ||
        (request.operation === 'resume' && (!row.paused || !row.applied)) ||
        row.paused !== entry.paused || !isDeepStrictEqual(row.config, entry.config)) {
      throw new Error(`Runner configuration changed during release: ${entry.name}`);
    }
    if (request.operation === 'change') {
      if (!row.paused) throw new Error(`Pause ${entry.name} before changing its launch template`);
      const active = await db.prepare("SELECT 1 FROM pipeline_job_attempt WHERE provider_id=? AND status<>'completed'").get(BigInt(entry.id));
      if (active) throw new Error(`Active job prevents replacing ${entry.name}`);
      await db.prepare("UPDATE pipeline_provider SET config_json=?,config_revision=config_revision+1,control_status='pending' WHERE id=?").run(
        JSON.stringify({ ...row.config, ...entry.changes }), BigInt(entry.id));
    } else {
      await db.prepare('UPDATE pipeline_provider SET paused=? WHERE id=?').run(request.operation === 'pause' ? 1 : 0, BigInt(entry.id));
    }
  }
  return true;
}

async function main() {
  const request = JSON.parse(process.argv[2]);
  const readOnly = ['state', 'attempt', 'release-targets'].includes(request.operation);
  const config = process.env.MOONHUB_POSTGRES_CONFIG;
  const db = config ? await require('/app/deploy/postgres-client.cjs').openDeploymentPostgres(config, readOnly)
    : new DatabaseSync(process.env.DB_PATH || '/data/moonhub.db', { readOnly, timeout: 5000 });
  try {
    await db.exec(readOnly ? 'BEGIN' : 'BEGIN IMMEDIATE');
    const value = await runnerState(db, request);
    await db.exec('COMMIT');
    console.log(JSON.stringify(value));
  } finally {
    await db.close();
  }
}

if (require.main === module) main().catch(error => { console.error(error.message); process.exitCode = 1; });
module.exports = { runnerState };
