// Invoked only by the root-owned deployment on the Web host.
const { openPostgres, SUPPORTED_SCHEMA_VERSIONS } = require(require('node:path').resolve(__dirname,
  process.argv[1] === '-' ? 'deploy/postgres-client.cjs' : 'postgres-client.cjs'));
const supportedSchemas = SUPPORTED_SCHEMA_VERSIONS || ['84', '85', '86', '87', '88', '89', '90', '91', '92', '93', '94', '95', '96', '97', '98', '99', '100', '101', '102', '103', '104', '105', '106', '107', '108'];
const { isDeepStrictEqual } = require('node:util');

async function runnerState(db, request, schemaVersion) {
  const ownerJoin = Number(schemaVersion) >= 99
    ? 'JOIN namespace t ON t.id=repo.namespace_id'
    : 'JOIN team t ON t.id=repo.team_id';
  const provider = async (id, includeRevoked = false) => {
    const query = `SELECT id,name,mode,paused,config_json,config_revision,observed_revision,revoked,
      applied_revision,control_status,controller_until_ms FROM pipeline_provider WHERE id=$1`;
    const row = (await db.query(query, [BigInt(id)])).rows[0];
    if (!row || (!includeRevoked && row.revoked)) throw new Error(`Missing release provider ${id}`);
    return {
      id: String(row.id), name: row.name, mode: row.mode, paused: Number(row.paused),
      config: JSON.parse(row.config_json), revision: String(row.config_revision),
      ...(includeRevoked ? { revoked: Number(row.revoked) } : {}),
      applied: String(row.config_revision) === String(row.applied_revision) &&
        String(row.config_revision) === String(row.observed_revision) && row.control_status === 'applied' &&
        Number(row.controller_until_ms) > Date.now(),
      acknowledged: String(row.config_revision) === String(row.applied_revision) &&
        String(row.config_revision) === String(row.observed_revision) &&
        ['applied', 'replacing'].includes(row.control_status) && Number(row.controller_until_ms) > Date.now(),
    };
  };
  if (request.operation === 'state') {
    const snapshots = [];
    for (const entry of request.providers) {
      const row = await provider(entry.id, request.include_revoked === true);
      const active = (await db.query("SELECT COUNT(*) AS count FROM pipeline_job_attempt WHERE provider_id=$1 AND status<>'completed'", [BigInt(entry.id)])).rows[0];
      snapshots.push({ ...row, active: Number(active.count) });
    }
    return snapshots;
  }
  if (request.operation === 'release-targets') {
    const query = "SELECT id,name,config_json FROM pipeline_provider WHERE revoked=FALSE AND paused=FALSE AND mode='asg'";
    const ids = new Set(request.providers.map(entry => entry.id));
    for (const row of (await db.query(query)).rows) {
      const mode = JSON.parse(row.config_json).execution_mode;
      if (['linux-ci', 'windows-vm'].includes(mode) && !ids.has(String(row.id))) {
        throw new Error(`Enabled ASG provider is missing from the release policy: ${row.name}`);
      }
    }
    const findGroup = `SELECT member.provider_id, p.mode, p.revoked,
      (p.repository_scope='all' OR binding.repository_id IS NOT NULL) AS authorized
      FROM pipeline_runner_group g
      JOIN pipeline_runner_group_repository grant_repo ON grant_repo.group_id=g.id
      JOIN repository repo ON repo.id=grant_repo.repository_id
      ${ownerJoin}
      LEFT JOIN pipeline_runner_group_provider member ON member.group_id=g.id
      LEFT JOIN pipeline_provider p ON p.id=member.provider_id
      LEFT JOIN pipeline_provider_repository binding ON binding.provider_id=p.id AND binding.repository_id=repo.id
      WHERE g.name=$1 AND t.name_key=$2 AND repo.name=$3 AND repo.ready=TRUE`;
    for (const target of request.targets) {
      const members = (await db.query(findGroup, [target.group, request.owner, request.repo])).rows;
      const member = members[0];
      if (members.length !== 1 || String(member.provider_id) !== target.id) {
        throw new Error(`Canary group ${target.group} must grant the canary repository access to exactly provider ${target.id}`);
      }
      if (member.revoked || !member.authorized ||
          (!ids.has(target.id) || member.mode !== 'asg')) {
        throw new Error(`Provider ${target.id} cannot accept the canary repository through ${target.group}`);
      }
    }
    return true;
  }
  if (request.operation === 'attempt') {
    const matches = (await db.query(`SELECT a.provider_id,a.conclusion,w.worker_key,
      (EXISTS (SELECT 1 FROM pipeline_step s WHERE s.attempt_id=a.id AND s.step_id='checkout' AND s.state='success')
            AND EXISTS (SELECT 1 FROM pipeline_step s WHERE s.attempt_id=a.id AND s.step_id='verify-head' AND s.state='success')) AS checked_out
      FROM pipeline_run r JOIN pipeline_job j ON j.run_id=r.id
      JOIN pipeline_job_attempt a ON a.job_id=j.id LEFT JOIN pipeline_worker w ON w.id=a.worker_id
      JOIN repository repo ON repo.id=r.repository_id ${ownerJoin}
      WHERE t.name_key=$1 AND repo.name=$2 AND r.number=$3 AND j.job_key=$4 AND r.commit_sha=$5`, [request.owner, request.repo, BigInt(request.number), request.job, request.commit])).rows;
    if (matches.length !== 1) throw new Error('Expected exactly one canary attempt and runner binding');
    const row = matches[0];
    return { provider: String(row.provider_id), worker: row.worker_key, actual: row.conclusion, checked_out: row.checked_out };
  }
  if (!['pause', 'change', 'roll', 'roll-restore', 'resume'].includes(request.operation)) throw new Error('Invalid runner deployment operation');
  for (const entry of request.providers) {
    const row = await provider(entry.id);
    if (row.name !== entry.name || row.mode !== 'asg' || row.revision !== entry.revision ||
        (request.operation === 'resume' && (!row.paused || !row.applied)) ||
        row.paused !== entry.paused || !isDeepStrictEqual(row.config, entry.config)) {
      throw new Error(`Runner configuration changed during release: ${entry.name}`);
    }
    if (request.operation === 'change' || request.operation === 'roll' || request.operation === 'roll-restore') {
      if (request.operation === 'change' && !row.paused) throw new Error(`Pause ${entry.name} before changing its launch template`);
      const active = (await db.query("SELECT 1 FROM pipeline_job_attempt WHERE provider_id=$1 AND status<>'completed'", [BigInt(entry.id)])).rows[0];
      if (request.operation === 'change' && active) throw new Error(`Active job prevents replacing ${entry.name}`);
      const updated = await db.query("UPDATE pipeline_provider SET config_json=$1,config_revision=config_revision+1,control_status='pending' WHERE id=$2 AND config_revision=$3 RETURNING config_revision", [
        JSON.stringify({ ...row.config, ...entry.changes }), BigInt(entry.id), BigInt(entry.revision),
      ]);
      if (updated.rows.length !== 1) throw new Error(`Runner configuration changed during release: ${entry.name}`);
    } else {
      await db.query('UPDATE pipeline_provider SET paused=$1 WHERE id=$2', [request.operation === 'pause', BigInt(entry.id)]);
    }
  }
  return true;
}

async function main() {
  const request = JSON.parse(process.argv[2]);
  const readOnly = ['state', 'attempt', 'release-targets'].includes(request.operation);
  const db = await openPostgres(process.env.MOONHUB_POSTGRES_CONFIG);
  try {
    await db.query(readOnly ? 'BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY' : 'BEGIN ISOLATION LEVEL READ COMMITTED');
    if (!readOnly) {
      await db.query("SET LOCAL lock_timeout = '2min'");
      await db.query("SET LOCAL statement_timeout = '150s'");
    }
    const schema = (await db.query('SELECT version::text FROM moonhub_schema')).rows;
    if (schema.length !== 1 || !supportedSchemas.includes(schema[0].version)) throw new Error('Unsupported database version');
    if (!readOnly) {
      await db.query('SELECT id FROM pipeline_provider WHERE id=ANY($1::bigint[]) ORDER BY id FOR UPDATE',
        [request.providers.map(entry => BigInt(entry.id))]);
    }
    const value = await runnerState(db, request, schema[0].version);
    await db.query('COMMIT');
    console.log(JSON.stringify(value));
  } catch (error) {
    try { await db.query('ROLLBACK'); } catch {}
    throw error;
  } finally {
    await db.end();
  }
}

main().catch(error => { console.error(error.message); process.exitCode = 1; });
