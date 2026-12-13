// Host deployment owns the stopped local controller; never read its credentials.
const fs = require('node:fs');
const { DatabaseSync } = require('node:sqlite');
const config = process.env.MOONHUB_POSTGRES_CONFIG;
const postgres = config && require(require('node:path').resolve(__dirname,
  process.argv[1] === '-' ? 'deploy/postgres-client.cjs' : 'postgres-client.cjs'));
async function main() {
  let db;
  try {
    const [operation, name, argument, previousController] = process.argv.slice(2);
    const managedRead = ['inventory','preflight','verify-release','verify-recovery','recovery-check'].includes(operation);
    const readOnly = managedRead || operation === 'verify' || operation === 'current-image';
    db = postgres ? await postgres.openDeploymentPostgres(config, readOnly)
      : new DatabaseSync(process.env.DB_PATH || '/data/moonhub.db', {readOnly, timeout:5000});
    await db.exec(readOnly ? 'BEGIN' : 'BEGIN IMMEDIATE');
    if (operation === 'pause-recovery') {
      const saved = JSON.parse(argument);
      if (saved?.format !== 2 || !/^[1-9][0-9]*$/.test(saved.before?.id || '')) throw new Error('Invalid recovery provider identity');
      await db.prepare('UPDATE pipeline_provider SET paused=1 WHERE id=?').run(BigInt(saved.before.id));
    } else {
    const query = db.prepare('SELECT * FROM pipeline_provider WHERE name=?');
    query.setReadBigInts(true);
    const provider = await query.get(name);
    if (!provider || provider.mode !== 'docker' || provider.revoked !== 0n) throw new Error('Expected the existing active Docker provider');
    const config = JSON.parse(provider.config_json);
    const inactive = async () => {
      if (provider.paused !== 1n) throw new Error('Pause the Docker provider first');
      const active = (await db.prepare("SELECT COUNT(*) AS count FROM pipeline_job_attempt WHERE provider_id=? AND status<>'completed'").get(provider.id)).count;
      if (active) throw new Error('Active Docker attempts prevent controller replacement');
    };
    const columns = (await db.prepare(postgres ? "SELECT column_name AS name FROM information_schema.columns WHERE table_schema=current_schema() AND table_name='pipeline_provider_environment'" : 'PRAGMA table_info(pipeline_provider_environment)').all()).map(row => row.name);
    const hasHistory = columns.includes('current_environment_id');
    const environments = async () => columns.length ? (await db.prepare('SELECT * FROM pipeline_provider_environment WHERE provider_id=?' + (hasHistory ? ' AND current_environment_id IS NULL ORDER BY ordinal,id' : ' ORDER BY id')).all(provider.id)).map((row,index) => ({
      id:String(row.id), name:row.name, environment:JSON.parse(row.environment_json), labels_json:row.labels_json,
      is_default:Number(row.is_default), ordinal:Number(row.ordinal === undefined ? index : row.ordinal), release_json:row.release_json || null,
    })) : [];
    const authorization = async () => {
      const tables = ['pipeline_provider_label','pipeline_provider_repository','pipeline_runner_group_provider'];
      const entries = [];
      for (const table of tables) {
        const exists = await db.prepare(postgres
          ? 'SELECT 1 FROM information_schema.tables WHERE table_schema=current_schema() AND table_name=?'
          : "SELECT 1 FROM sqlite_schema WHERE type='table' AND name=?").get(table);
        const order = table === 'pipeline_provider_label' ? 'label' : table === 'pipeline_provider_repository' ? 'repository_id' : 'group_id';
        const rows = exists ? await db.prepare('SELECT * FROM ' + table + ' WHERE provider_id=? ORDER BY ' + order).all(provider.id) : [];
        entries.push([table, rows]);
      }
      return entries;
    };
    const snapshot = async () => ({id:String(provider.id),name:provider.name,mode:provider.mode,revoked:Number(provider.revoked),
      repository_scope:provider.repository_scope, authorization:await authorization(), revision:String(provider.config_revision),
      config, environments:await environments()});
    const canonical = value => Array.isArray(value) ? value.map(canonical) : value && typeof value === 'object' ? Object.fromEntries(Object.keys(value).sort().map(key => [key,canonical(value[key])])) : value;
    const equal = (a,b) => JSON.stringify(canonical(a)) === JSON.stringify(canonical(b));
    const fail = message => {throw new Error(message);};
    const validatePolicy = async policy => {
      const current = await environments();
      if (policy === null) {
        if (current.length) fail('Named environments require MOONHUB_DIND_ENVIRONMENTS_FILE; use an explicit empty list for manually pinned environments');
        return [];
      }
      if (policy?.format !== 1 || policy.provider?.id !== String(provider.id) || policy.provider?.name !== provider.name || !Array.isArray(policy.environments)) fail('Managed policy provider identity or format does not match the database');
      const seen = new Set();
      for (const declaration of policy.environments) {
        const value = current.find(value => value.name === declaration.name);
        if (!value || seen.has(value.id) || declaration.selector !== value.environment.selector || declaration.architecture !== value.environment.architecture) fail('Managed declaration does not match a unique current environment');
        if (declaration.architecture !== 'x64' || !['debian-12','ubuntu-22.04','ubuntu-24.04'].includes(declaration.selector)) fail('Managed images support only Debian 12 / Ubuntu 22.04 / Ubuntu 24.04 on x64');
        seen.add(value.id);
      }
      if (seen.size && !await db.prepare("SELECT 1 FROM pipeline_provider_label WHERE provider_id=? AND label='linux'").get(provider.id)) fail('Managed environments require an existing Linux Docker provider');
      return current.filter(value => seen.has(value.id));
    };
    const archive = id => db.prepare('INSERT INTO pipeline_provider_environment(provider_id,name,environment_json,labels_json,is_default,ordinal,current_environment_id,release_json) SELECT provider_id,name,environment_json,labels_json,0,ordinal,id,release_json FROM pipeline_provider_environment WHERE id=? AND provider_id=? AND current_environment_id IS NULL').run(id,provider.id);
    const updateBindings = async (bindings, release) => {
      for (const binding of bindings) {
        const current = (await environments()).find(value => value.id === binding.id);
        if (!current) fail('Environment identity changed');
        if (equal(current.environment,binding.environment)) {
          if (release !== undefined && current.release_json !== JSON.stringify(release)) await db.prepare('UPDATE pipeline_provider_environment SET release_json=? WHERE id=? AND provider_id=?').run(JSON.stringify(release),BigInt(binding.id),provider.id);
          continue;
        }
        await archive(BigInt(binding.id));
        await db.prepare('UPDATE pipeline_provider_environment SET environment_json=?,release_json=? WHERE id=? AND provider_id=? AND current_environment_id IS NULL').run(JSON.stringify(binding.environment),release === undefined ? binding.release_json : JSON.stringify(release),BigInt(binding.id),provider.id);
      }
    };
    if (operation === 'inventory') {
      const current = await environments();
      const archived = hasHistory ? await db.prepare('SELECT DISTINCT environment_json FROM pipeline_provider_environment WHERE provider_id=? AND current_environment_id IS NOT NULL').all(provider.id) : [];
      console.log(JSON.stringify({format:1,provider:{id:String(provider.id),name:provider.name},environments:current,
        protected_images:[config.runner_image,...current.map(row => row.environment.image)],
        historical_images:[...new Set(archived.map(row => JSON.parse(row.environment_json).image))]}));
    } else if (operation === 'preflight') {
      const managed = await validatePolicy(JSON.parse(argument));
      console.log(JSON.stringify({format:1,policy:JSON.parse(argument),before:await snapshot(),managed:managed.map(value => value.id)}));
    } else if (operation === 'switch-release') {
      await inactive();
      if (!hasHistory) fail('Upgrade Web to schema 68 before switching managed images');
      const journal = JSON.parse(argument);
      if (journal.format !== 2 || !equal(await snapshot(),journal.before)) fail('Configuration or authorization changed after preflight; refusing release switch');
      const managed = (await validatePolicy(journal.policy)).map(value => value.id);
      if (!equal(managed,journal.managed)) fail('Managed policy changed after preflight');
      await updateBindings(journal.after.environments.filter(value => managed.includes(value.id)),journal.release);
      if (!equal(journal.before.config,journal.after.config) || !equal(journal.before.environments.map(e=>e.environment),journal.after.environments.map(e=>e.environment))) {
        await db.prepare("UPDATE pipeline_provider SET config_json=?,config_revision=config_revision+1,control_status='pending' WHERE id=?").run(JSON.stringify(journal.after.config),provider.id);
      }
      console.log('Managed release bindings committed.');
    } else if (operation === 'restore-release' || operation === 'recovery-check') {
      const journal = JSON.parse(argument);
      const actual = await snapshot();
      const before = journal.before, after = journal.after;
      if (journal.format !== 2 || !equal(actual.authorization,before.authorization) || actual.id !== before.id || actual.name !== before.name || actual.repository_scope !== before.repository_scope) fail('Recovery identity/authorization conflict; keep DinD paused');
      const bindingsEqual = (a,b) => equal(a.map(e => [e.id,e.name,e.environment,e.is_default,e.ordinal]),b.map(e => [e.id,e.name,e.environment,e.is_default,e.ordinal]));
      const old = equal(actual.config,before.config) && bindingsEqual(actual.environments,before.environments) && actual.revision === before.revision;
      const restored = equal(actual.config,before.config) && bindingsEqual(actual.environments,before.environments) && BigInt(actual.revision) === BigInt(after.revision)+1n;
      const installed = equal(actual.config,after.config) && bindingsEqual(actual.environments,after.environments) && actual.revision === after.revision;
      if (!old && !installed && !restored) fail('Recovery configuration conflict; keep DinD paused and inspect the recovery journal');
      if (operation === 'restore-release') {
        await inactive();
        if (installed && !old) {
          await updateBindings(before.environments);
          await db.prepare("UPDATE pipeline_provider SET config_json=?,config_revision=config_revision+1,control_status='pending' WHERE id=?").run(JSON.stringify(before.config),provider.id);
        }
      }
      const recoveryRevision = installed && !old ? String(BigInt(actual.revision)+1n) : actual.revision;
      console.log(JSON.stringify({...journal,after:{...before,revision:recoveryRevision}}));
    } else if (operation === 'verify-release' || operation === 'verify-recovery') {
      const journal = JSON.parse(argument), actual = await snapshot();
      const expected = journal.after;
      if (actual.id !== expected.id || actual.name !== expected.name || actual.revision !== expected.revision || actual.repository_scope !== expected.repository_scope || !equal(actual.authorization,expected.authorization) || !equal(actual.config,expected.config) || !equal(actual.environments.map(e=>[e.id,e.environment,e.is_default,e.ordinal]),expected.environments.map(e=>[e.id,e.environment,e.is_default,e.ordinal]))) fail('Current named environments do not match the release manifest');
      const legacyRecovery = operation === 'verify-recovery' && Number(provider.environment_protocol || 0) < 2;
      if (legacyRecovery) {
        if (provider.observed_revision !== provider.config_revision || provider.controller_until_ms <= BigInt(Date.now())) fail('Recovered legacy controller has not observed the restored bindings');
      } else if (provider.observed_revision !== provider.config_revision || provider.applied_revision !== provider.config_revision || provider.control_status !== 'applied' || provider.controller_until_ms <= BigInt(Date.now()) || (previousController && provider.controller_id === previousController)) fail('Replacement controller has not applied the release revision');
      const worker = await db.prepare("SELECT * FROM pipeline_worker WHERE provider_id=? AND worker_key=? AND state IN ('ready','busy') AND draining=0 AND applied_revision=? AND last_seen_ms>?").get(provider.id,'docker-'+provider.controller_id,provider.config_revision,Date.now()-15000);
      if (!legacyRecovery && (!worker || worker.environment_protocol !== 2 || !actual.environments.every(value => JSON.parse(worker.prepared_environments_json).includes(value.id)))) fail('Version 2 worker has not prepared every current release environment');
      console.log('Controller, ready worker and every named binding match the release.');
    } else if (operation === 'current-image') {
      if (typeof config.runner_image !== 'string' || !config.runner_image || /\s/.test(config.runner_image)) throw new Error('Docker provider has no valid saved runner image');
      console.log(config.runner_image);
    } else if (operation === 'retire') {
      // The caller stopped systemd and checked that no task container remains.
      await inactive();
      await db.prepare("UPDATE pipeline_worker SET state='drained',draining=1 WHERE provider_id=? AND state NOT IN ('drained','failed')").run(provider.id);
      await db.prepare('UPDATE pipeline_provider SET controller_until_ms=0 WHERE id=?').run(provider.id);
      console.log(provider.controller_id || '');
    } else if (operation === 'image') {
      await inactive();
      if (!argument || /\s/.test(argument)) throw new Error('Expected a task image');
      if (typeof config.runner_image !== 'string') throw new Error('Docker provider has no saved runner image');
      // Write the recovery record before committing, as with provider pause state.
      fs.writeSync(1, JSON.stringify({id:String(provider.id), name, previous_image:config.runner_image, installed_image:argument}) + '\n');
      if (config.runner_image !== argument) {
        config.runner_image = argument;
        await db.prepare("UPDATE pipeline_provider SET config_json=?,config_revision=config_revision+1,control_status='pending' WHERE id=?").run(JSON.stringify(config), provider.id);
      }
    } else if (operation === 'restore-image') {
      await inactive();
      const saved = JSON.parse(argument);
      if (saved.id !== String(provider.id) || saved.name !== name || typeof saved.previous_image !== 'string' || ![saved.previous_image,saved.installed_image].includes(config.runner_image)) throw new Error('Docker image changed since this recovery record');
      if (config.runner_image !== saved.previous_image) {
        config.runner_image = saved.previous_image;
        await db.prepare("UPDATE pipeline_provider SET config_json=?,config_revision=config_revision+1,control_status='pending' WHERE id=?").run(JSON.stringify(config), provider.id);
      }
    } else if (operation === 'pause') {
      // Pausing stops new claims without interrupting an already running task.
      await db.prepare('UPDATE pipeline_provider SET paused=1 WHERE id=?').run(provider.id);
    } else if (operation === 'verify') {
      if (config.runner_image !== argument || provider.observed_revision !== provider.config_revision || provider.controller_until_ms <= BigInt(Date.now())) throw new Error('Docker controller has not observed the deployed image');
      if (previousController && provider.controller_id === previousController) throw new Error('Previous Docker controller still owns the lease');
      if (provider.paused === 0n) {
        if (provider.applied_revision !== provider.config_revision || provider.control_status !== 'applied') throw new Error('Docker controller has not applied the deployed image');
        const worker = await db.prepare("SELECT 1 FROM pipeline_worker WHERE provider_id=? AND worker_key=? AND state IN ('ready','busy') AND draining=0 AND applied_revision=? AND last_seen_ms>?").get(provider.id, 'docker-' + provider.controller_id, provider.config_revision, Date.now()-15000);
        if (!worker) throw new Error('Deployed Docker worker has not reported readiness');
      }
      console.log('Docker controller and saved task image match the deployed release.');
    } else {
      throw new Error('Expected current-image, retire, image, restore-image, pause or verify');
    }
    }
    await db.exec('COMMIT');
  } catch (error) {
    try { await db?.exec('ROLLBACK'); } catch {}
    console.error('Production Docker controller: ' + error.message);
    process.exitCode = 1;
  } finally { await db?.close(); }

}
main().catch(error => { console.error(error.message); process.exitCode = 1; });
