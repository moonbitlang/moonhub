const { createTestDatabase, PostgresFixture } = require('./fixtures/postgres.cjs');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const net = require('node:net');
const { randomBytes } = require('node:crypto');
const { execFileSync, spawn } = require('node:child_process');
const { createRequire } = require('node:module');
const { chromium } = createRequire(path.resolve(__dirname, '../js/package.json'))('playwright');

const root = path.resolve(__dirname, '..');
const output = path.join(root, '_build', 'provider-config-browser');
const temp = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-provider-config-'));
const password = randomBytes(24).toString('hex');
const binary = process.env.MOONHUB_BINARY || path.join(root, '_build/native/debug/build/hackwaly/moonhub_server/moonhub_server.exe');
const env = { ...process.env, MOONHUB_POSTGRES_CONFIG: createTestDatabase({ previewDir: temp }), MAIL_OUTBOX_DIR: path.join(temp, 'mail') };
let server, browser, controller, keep = false;
let controllerOutput = '';

async function until(check, message) {
  for (let i = 0; i < 150; i++) {
    if (await check()) return;
    if (controller && controller.exitCode !== null) throw new Error('Runner exited: ' + controllerOutput);
    await new Promise(resolve => setTimeout(resolve, 200));
  }
  throw new Error(message);
}

async function capture(page, state) {
  if (process.argv.includes('--environments') && !state.startsWith('environments')) return;
  for (const [name, width] of [['desktop', 1280], ['mobile', 390], ['small-mobile', 320]]) {
    await page.setViewportSize({ width, height: 900 });
    await page.waitForFunction(() => document.documentElement.dataset.hydrated === 'true');
    await page.evaluate(() => document.fonts.ready);
    // Full-page captures preserve sticky elements at their current scroll offset.
    // Reset test focus and scroll before capturing the page, not production CSS.
    await page.evaluate(async () => {
      if (document.activeElement instanceof HTMLElement) document.activeElement.blur();
      window.scrollTo({ top: 0, left: 0, behavior: 'instant' });
      await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
    });
    const shell = await page.evaluate(() => ({
      headers: document.querySelectorAll('.site-header').length,
      sidebars: document.querySelectorAll('#app-sidebar').length,
      mains: document.querySelectorAll('#main-content').length,
      pages: document.querySelectorAll('#moonhub-page').length,
    }));
    if (shell.headers !== 1 || shell.sidebars !== 1 || shell.mains !== 1 || shell.pages !== 1) {
      fs.writeFileSync(path.join(output, 'duplicate-shell.html'), await page.content());
    }
    assert.deepEqual(shell, { headers: 1, sidebars: 1, mains: 1, pages: 1 }, `${state}/${name}: single page shell`);
    await page.waitForFunction(() => {
      const sidebar = document.querySelector('#app-sidebar');
      if (!sidebar || getComputedStyle(sidebar).position !== 'fixed') return true;
      return getComputedStyle(sidebar).visibility === 'hidden' && sidebar.getBoundingClientRect().right <= 1;
    });
    const layout = await page.evaluate(() => {
      const width = document.documentElement.clientWidth;
      const controls = [...document.querySelectorAll('main a, main button, main select, main summary, main input:not([type=hidden])')].filter(e => e.checkVisibility());
      const outside = controls.filter(e => { const r = e.getBoundingClientRect(); return r.left < -1 || r.right > width + 1; }).map(e => e.textContent || e.id);
      const overlaps = [];
      for (let i = 0; i < controls.length; i++) for (let j = i + 1; j < controls.length; j++) {
        if (controls[i].contains(controls[j]) || controls[j].contains(controls[i])) continue;
        const a = controls[i].getBoundingClientRect(), b = controls[j].getBoundingClientRect();
        if (Math.min(a.right, b.right) - Math.max(a.left, b.left) > 1 && Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top) > 1) overlaps.push([controls[i].id, controls[j].id]);
      }
      return { overflow: document.documentElement.scrollWidth > width, outside, overlaps };
    });
    assert.deepEqual(layout, { overflow: false, outside: [], overlaps: [] }, `${state}/${name}`);
    const geometry = await page.evaluate(() => ({
      viewport: [innerWidth, innerHeight],
      scroll: [scrollX, scrollY],
      document: [document.documentElement.scrollWidth, document.documentElement.scrollHeight],
      shells: [...document.querySelectorAll('.site-header, #app-sidebar, #main-content')].map(element => {
        const r = element.getBoundingClientRect();
        return { name: element.id || element.className, top: r.top, bottom: r.bottom, height: r.height };
      }),
      workersGap: document.querySelector('.provider-execution-workers').getBoundingClientRect().top - document.querySelector('form.form-stack').getBoundingClientRect().bottom,
      skipLinkBottom: document.querySelector('.skip-link').getBoundingClientRect().bottom,
    }));
    assert.deepEqual(geometry.scroll, [0, 0], `${state}/${name}: full-page capture starts at top`);
    assert.equal(geometry.shells[0].top, 0, `${state}/${name}: header stays at viewport top`);
    assert.ok(geometry.skipLinkBottom <= 0, `${state}/${name}: unfocused skip link stays outside viewport`);
    assert.ok(geometry.workersGap >= 24, `${state}/${name}: workers section spacing`);
    fs.writeFileSync(path.join(output, `${state}-${name}.json`), JSON.stringify(geometry, null, 2));
    await page.screenshot({ path: path.join(output, `${state}-${name}-viewport.png`), fullPage: false, animations: 'disabled' });
    await page.screenshot({ path: path.join(output, `${state}-${name}.png`), fullPage: true, animations: 'disabled' });
  }
}

async function main() {
  fs.mkdirSync(output, { recursive: true });
  fs.mkdirSync(path.join(temp, 'repos'));
  fs.cpSync(path.join(root, 'db'), path.join(temp, 'db'), { recursive: true });
  fs.writeFileSync(path.join(temp, 'password'), password, { mode: 0o600 });
  const listener = net.createServer();
  await new Promise(resolve => listener.listen(0, '127.0.0.1', resolve));
  const port = listener.address().port;
  await new Promise(resolve => listener.close(resolve));
  const base = `http://127.0.0.1:${port}`;
  const log = fs.openSync(path.join(output, 'server.log'), 'w', 0o600);
  server = spawn(binary, [path.join(temp, 'repos'), '--assets', path.join(root, 'assets'), '--host', '127.0.0.1', '--port', String(port), '--root-user', 'root', '--root-password-file', path.join(temp, 'password')], {
    cwd: temp, env, detached: true, stdio: ['ignore', log, log],
  });
  fs.closeSync(log);
  let ready = false;
  for (let i = 0; i < 100; i++) {
    if (server.exitCode !== null) throw new Error(fs.readFileSync(path.join(output, 'server.log'), 'utf8'));
    try { ready = (await fetch(base + '/-/login')).ok; } catch {}
    if (ready) break;
    await new Promise(resolve => setTimeout(resolve, 100));
  }
  assert.ok(ready, 'local test server never started');
  let cookie;
  async function post(route, fields) {
    const response = await fetch(base + route, { method: 'POST', redirect: 'manual', headers: cookie ? { Cookie: cookie } : {}, body: new URLSearchParams(fields) });
    if (response.headers.get('set-cookie')) cookie = response.headers.get('set-cookie').split(';')[0];
    await response.text();
    assert.equal(response.status, 303);
  }
  await post('/-/login', { name_key: 'root', password });
  await post('/-/change-password', { new_password: password, confirm_password: password });
  const tokenFile = path.join(temp, 'provider-token');
  fs.writeFileSync(tokenFile, randomBytes(32).toString('hex'), { mode: 0o600 });
  execFileSync(binary, ['pipeline-provider-create', '--name', 'dind', '--token-file', tokenFile, '--admin', 'root'], { cwd: temp, env, stdio: 'pipe' });
  // Run the real CLI against the real MoonHub server; only AWS is simulated.
  const cloudState = path.join(temp, 'cloud.json');
  fs.writeFileSync(cloudState, JSON.stringify({
    configurations: [],
    maxima: { 'local-on-demand': 2, 'local-spot': 1 },
  }));
  const adapter = path.join(temp, 'aws-adapter');
  fs.writeFileSync(adapter, `#!${process.execPath}
const fs = require('node:fs'), assert = require('node:assert/strict');
const args = process.argv.slice(2), file = ${JSON.stringify(cloudState)};
const state = JSON.parse(fs.readFileSync(file));
let result = null;
if (args[0] === 'ec2' && args[1] === 'describe-instance-types') result = [{cpus:2,memory_mib:8192,architectures:['x86_64']}];
else if (args[0] === 'ec2' && args[1] === 'describe-launch-template-versions') result = [{image:'ami-local',tokens:'required',hop:1,disks:[{Encrypted:true,DeleteOnTermination:true}]}];
else if (args[0] === 'ec2' && args[1] === 'describe-images') result = [{ architecture: 'x86_64', platform: null }];
else if (args[0] === 'autoscaling' && args[1] === 'describe-auto-scaling-groups') {
  const name = args[args.indexOf('--auto-scaling-group-names') + 1];
  result = [{ name, min: 0, max: state.maxima[name], desired: 0, instances: [] }];
} else if (args[0] === 'autoscaling' && args[1] === 'update-auto-scaling-group' && args.includes('--max-size')) {
  const name = args[args.indexOf('--auto-scaling-group-name') + 1];
  const maximum = Number(args[args.indexOf('--max-size') + 1]);
  assert.ok(maximum > state.maxima[name], 'shrinking the AWS maximum can force scale-in');
  state.maxima[name] = maximum;
  fs.writeFileSync(file, JSON.stringify(state));
} else if (args[0] === 'autoscaling' && args[1] === 'update-auto-scaling-group') {
  const input = args[args.indexOf('--cli-input-json')+1];
  const request = JSON.parse(fs.readFileSync(input.slice(7)));
  assert.equal(request.NewInstancesProtectedFromScaleIn, true);
  state.configurations.push(request.MixedInstancesPolicy.LaunchTemplate.Overrides[0].InstanceType);
  fs.writeFileSync(file, JSON.stringify(state));
} else if (args[0] === 'autoscaling' && args[1] === 'set-desired-capacity') {
  const name = args[args.indexOf('--auto-scaling-group-name') + 1];
  state.requested = Number(args[args.indexOf('--desired-capacity') + 1]);
  assert.ok(state.requested <= state.maxima[name], 'desired capacity exceeds the AWS maximum');
  fs.writeFileSync(file, JSON.stringify(state));
} else throw Error('Unexpected AWS command: '+args.slice(0,2).join(' '));
if (result !== null) console.log(JSON.stringify(result));
`, { mode: 0o700 });
  const runnerBinary = process.env.MOONHUB_RUNNER_BINARY || path.join(root, '_build/native/debug/build/hackwaly/moonhub_runner/cmd/moonhub-runner/moonhub-runner.exe');
  const controllerState = path.join(temp, 'controller');
  controller = spawn(runnerBinary, [
    'run', '--server', base, '--allow-http', '--name', 'dind', '--mode', 'asg', '--linux-ci',
    '--registration-token-file', tokenFile, '--state-dir', controllerState,
    '--aws', adapter, '--asg', 'local-on-demand', '--spot-asg', 'local-spot',
    '--launch-template', 'lt-local', '--instance-types', 'm6a.large,c6a.large',
    '--runner-image', 'moonhub:runner',
  ], { cwd: temp, env, stdio: ['ignore', 'pipe', 'pipe'] });
  controller.stdout.on('data', data => { controllerOutput += data; });
  controller.stderr.on('data', data => { controllerOutput += data; });
  await until(() => fs.existsSync(path.join(controllerState, 'registered.json')), 'Runner registration timed out');
  await until(() => JSON.parse(fs.readFileSync(cloudState)).configurations.length >= 2, 'Initial configuration never reached the backend');
  assert.equal(fs.statSync(path.join(controllerState, 'provider-token')).mode & 0o777, 0o600);
  browser=await chromium.launch({headless:true,...(process.env.CHROMIUM_EXECUTABLE ? {executablePath:process.env.CHROMIUM_EXECUTABLE} : {})});
  const context=await browser.newContext();
  const split=cookie.indexOf('=');
  await context.addCookies([{name:cookie.slice(0,split),value:cookie.slice(split+1),url:base}]);
  const page=await context.newPage();
  const configuration=page.locator('form[action$="/configuration"]');
  const errors=[]; page.on('pageerror',e => errors.push(e.message));
  await page.goto(base+'/-/admin/pipelines/providers');
  await page.getByRole('link',{name:'Configure dind',exact:true}).click();
  await page.getByRole('heading',{name:'Execution settings',exact:true}).waitFor();
  assert.equal(await configuration.getByLabel('Runner image',{exact:true}).inputValue(),'moonhub:runner');
  assert.equal(await configuration.locator('.field').count(), 11);
  assert.equal(await page.getByLabel('Standby workers', { exact: true }).inputValue(), '0');
  assert.equal(await page.getByLabel('Memory limit per task (MiB)', { exact: true }).inputValue(), '4096');
  await capture(page,'settings');
  await page.getByLabel('CPU limit per task',{exact:true}).fill('1');
  await page.getByLabel('Instance type',{exact:true}).selectOption('c6a.large');
  await page.getByLabel('Maximum workers', { exact: true }).fill('6');
  await page.getByLabel('Standby workers', { exact: true }).fill('6');
  await page.getByRole('button',{name:'Save configuration',exact:true}).click();
  await page.getByRole('status').filter({hasText:'Configuration 2'}).waitFor();
  assert.equal(await page.getByLabel('CPU limit per task',{exact:true}).inputValue(),'1');
  assert.equal(await page.getByLabel('Instance type',{exact:true}).inputValue(),'c6a.large');
  assert.equal(await page.getByLabel('Maximum workers', { exact: true }).inputValue(), '6');
  assert.equal(await page.getByLabel('Standby workers', { exact: true }).inputValue(), '6');
  await until(() => JSON.parse(fs.readFileSync(cloudState)).configurations.filter(type => type === 'c6a.large').length >= 2, 'Saved configuration never reached both ASGs');
  await until(async () => {
    await page.reload();
    return /Configuration 2 · observed 2 · applied 2 · applied\./.test(await page.getByRole('status').innerText());
  }, 'Runner never acknowledged revision 2');
  const expanded = JSON.parse(fs.readFileSync(cloudState));
  assert.deepEqual(expanded.maxima, { 'local-on-demand': 6, 'local-spot': 6 });
  assert.equal(expanded.requested, 6, 'standby capacity was limited by the old ASG maximum');
  // Seed only this isolated test database; production identities are untouched.
  const db = new PostgresFixture(env.MOONHUB_POSTGRES_CONFIG);
  try {
    const { id } = db.prepare("SELECT id FROM pipeline_provider WHERE name='dind'").get();
    const now = Date.now();
    const insert = db.prepare('INSERT INTO pipeline_worker(provider_id,worker_key,token_hash,state,draining,applied_revision,last_seen_ms,idle_since_ms) VALUES($1,$2,$3,$4,$5,2,$6,$7)');
    for (const [key, state, draining] of [['current-worker','ready',0],['draining-worker','ready',1],['old-failed-worker','failed',1],['stopped-worker','drained',1]]) {
      insert.run(id, key, 'fixture-' + key, state, draining, now, now);
    }
  } finally { db.close(); }
  await page.reload();
  const currentWorkers = page.locator('[data-current-workers]');
  const workerHistory = page.locator('.provider-worker-history');
  await page.getByRole('heading', { name: 'Current workers (2)', exact: true }).waitFor();
  assert.equal(await currentWorkers.locator('li').count(), 2);
  assert.ok((await currentWorkers.innerText()).includes('current-worker'));
  assert.ok((await currentWorkers.innerText()).includes('draining-worker'));
  assert.ok(!(await currentWorkers.innerText()).includes('old-failed-worker'));
  assert.equal(await workerHistory.getAttribute('open'), null);
  assert.equal(await page.locator('[data-worker-history]').isVisible(), false);
  await capture(page,'saved');
  const summary = workerHistory.locator('summary');
  await summary.focus();
  await page.keyboard.press('Enter');
  assert.equal(await page.locator('[data-worker-history]').isVisible(), true);
  assert.equal(await page.locator('[data-worker-history] li').count(), 2);
  const historicalText = await page.locator('[data-worker-history]').innerText();
  assert.ok(historicalText.includes('Stopped') && historicalText.includes('Failed'));
  assert.ok(!historicalText.includes('draining'));
  await capture(page,'history-open');
  await summary.focus();
  await page.keyboard.press('Space');
  assert.equal(await page.locator('[data-worker-history]').isVisible(), false);
  // Direct SSR hydration and repeated SPA navigation must each retain one shell.
  await page.reload();
  await page.waitForFunction(() => document.documentElement.dataset.hydrated === 'true');
  assert.equal(await page.locator('.site-header').count(), 1);
  assert.equal(await page.locator('#app-sidebar').count(), 1);
  assert.equal(await page.locator('#main-content').count(), 1);
  assert.equal(await page.getByLabel('CPU limit per task', { exact: true }).inputValue(), '1');
  await page.locator('#main-content').getByRole('link', { name: 'Pipeline providers', exact: true }).click();
  await page.getByRole('link', { name: 'Configure dind', exact: true }).click();
  await page.getByRole('heading', { name: 'Execution settings', exact: true }).waitFor();
  assert.equal(await page.locator('.site-header').count(), 1);
  assert.equal(await page.locator('#moonhub-page').count(), 1);
  const route = new URL(page.url()).pathname;
  assert.match(route, /^\/-\/admin\/pipelines\/providers\/[1-9][0-9]*\/configuration$/);
  const csrf=await configuration.locator('input[name=csrf_token]').inputValue();
  const current = await configuration.evaluate(form => Object.fromEntries(new FormData(form)));
  const conflict=await context.request.post(base+route,{form:{...current,csrf_token:csrf,revision:'1',config_runner_image:'stale'}});
  assert.equal(conflict.status(),409);
  assert.ok((await conflict.text()).includes('Configuration changed'));
  const invalid=await context.request.post(base+route,{form:{...current,csrf_token:csrf,revision:'2',config_runner_image:'<invalid>'+String.fromCharCode(10)}});
  assert.equal(invalid.status(),400);
  await page.setContent(await invalid.text());
  await page.getByRole('alert').waitFor();
  assert.equal(await page.locator('invalid').count(),0);
  assert.equal(await configuration.getByLabel('Runner image', { exact: true }).getAttribute('value'), '<invalid>'+String.fromCharCode(10));
  await page.goto(base + route);
  await page.getByLabel('Maximum workers', { exact: true }).fill('1');
  await page.getByRole('button', { name: 'Save configuration', exact: true }).click();
  await page.getByRole('status').filter({ hasText: 'Configuration 3' }).waitFor();
  await until(async () => {
    await page.reload();
    return /Configuration 3 · observed 3 · applied 3 · applied\./.test(await page.getByRole('status').innerText());
  }, 'Runner never acknowledged the lower worker limit');
  const reduced = JSON.parse(fs.readFileSync(cloudState));
  assert.equal(reduced.requested, 1);
  assert.deepEqual(reduced.maxima, expanded.maxima);
  const localRegistration = randomBytes(32).toString('hex');
  const localToken = randomBytes(32).toString('hex');
  const localTokenFile = path.join(temp, 'local-registration');
  fs.writeFileSync(localTokenFile, localRegistration, {mode: 0o600});
  execFileSync(binary, ['pipeline-provider-create', '--name', 'local-linux', '--token-file', localTokenFile, '--admin', 'root'], {cwd: temp, env, stdio: 'pipe'});
  async function providerRequest(endpoint, credential, body) {
    const response = await fetch(base + '/-/runner-api/v1/providers/' + endpoint, {
      method: 'POST', headers: {Authorization: 'Bearer ' + credential, 'Content-Type': 'application/json'},
      body: JSON.stringify({version: 1, ...body}),
    });
    assert.equal(response.status, 200);
    return response.json();
  }
  const local = await providerRequest('register', localRegistration, {
    name: 'local-linux', mode: 'docker', provider_token: localToken,
    schema: [{name: 'runner_image', title: 'Runner image', kind: 'text', help: '', required: true, choices: [], minimum: 0, maximum: 0}],
    defaults: {runner_image: 'moonhub:runner'},
  });
  await providerRequest('sync', localToken, {
    controller_id: 'browser-fixture', observed_revision: '1', applied_revision: '1', status: 'applied', environment_protocol: 1,
  });
  const localRoute = '/-/admin/pipelines/providers/' + local.id + '/configuration';
  await page.goto(base+localRoute);
  const environmentSection=page.locator('#linux-environments');
  await environmentSection.getByRole('heading',{name:'Linux environments',exact:true}).waitFor();
  const add=environmentSection.locator('.environment-add form');
  async function addEnvironment(name,selector,digest) {
    const disclosure=environmentSection.locator('.environment-add');
    if(await disclosure.getAttribute('open')===null) await disclosure.locator('summary').click();
    await add.getByLabel('Name',{exact:true}).fill(name);
    await add.getByLabel('Distribution',{exact:true}).selectOption(selector);
    await add.getByLabel('x64',{exact:true}).check();
    await add.getByLabel('Runner image',{exact:true}).fill('registry.example/runner@sha256:'+digest.repeat(64));
    await add.getByRole('button',{name:'Add environment',exact:true}).click();
    try { await environmentSection.locator('[data-environment="'+name+'"]').waitFor(); }
    catch(error) { throw new Error('Saving environment failed: '+await page.locator('#main-content').innerText(),{cause:error}); }
  }
  await addEnvironment('debian','debian-12','a');
  await addEnvironment('ubuntu','ubuntu-24.04','b');
  assert.equal(await environmentSection.locator('[data-environment]').count(),2);
  assert.match(await environmentSection.locator('[data-environment="debian"]').innerText(),/Default/);
  await environmentSection.locator('.environment-default').getByLabel('ubuntu',{exact:true}).check();
  await environmentSection.getByRole('button',{name:'Save default',exact:true}).click();
  await page.waitForFunction(()=>document.querySelector('[data-environment="ubuntu"] .provider-environment-title').textContent.includes('Default'));
  assert.ok((await environmentSection.innerText()).includes('share this provider'));
  assert.equal(await environmentSection.getByRole('button',{name:'Remove ubuntu',exact:true}).count(),0);
  await capture(page,'environments');
  const edit=environmentSection.locator('[data-environment="debian"] details');
  await edit.locator('summary').focus(); await page.keyboard.press('Enter');
  await edit.getByLabel('Runner image',{exact:true}).fill('runner:mutable');
  await edit.getByRole('button',{name:'Save environment',exact:true}).click();
  await environmentSection.getByRole('alert').waitFor();
  assert.ok((await environmentSection.getByRole('alert').innerText()).includes('@sha256:'));
  assert.equal(await environmentSection.locator('[data-environment="debian"] form.environment-form').getByLabel('Runner image',{exact:true}).inputValue(),'runner:mutable');
  const failedProfile=await environmentSection.locator('[data-environment="debian"] form.environment-form').evaluate(form=>Object.fromEntries(new FormData(form)));
  const stale=await context.request.post(base+localRoute.replace('/configuration','/environments'),{form:{...failedProfile,revision:'1'}});
  assert.equal(stale.status(),409);
  const noCsrf=await context.request.post(base+localRoute.replace('/configuration','/environments'),{form:{...failedProfile,csrf_token:''}});
  assert.equal(noCsrf.status(),403);
  await page.goto(base+localRoute);
  await environmentSection.getByRole('button',{name:'Remove debian',exact:true}).click();
  await page.waitForFunction(()=>document.querySelectorAll('[data-environment]').length===1);
  assert.ok((await environmentSection.locator('[data-environment="ubuntu"]').innerText()).includes('Default'));
  await page.reload();
  assert.equal(await environmentSection.locator('[data-environment]').count(),1);
  assert.deepEqual(errors,[]);
  assert.ok(!controllerOutput.includes(fs.readFileSync(path.join(controllerState, 'provider-token'), 'utf8')));
  console.log('Provider configuration acceptance passed: real CLI enrollment, ASG schema, environment add/edit/default/remove, CAS, CSRF, escaping, worker history, single page shell, desktop and mobile.');
  if (process.env.MOONHUB_KEEP_PREVIEW === '1') {
    fs.writeFileSync(path.join(output, 'preview.json'), JSON.stringify({ base, pid: server.pid, directory: temp, username: 'root', passwordFile: path.join(temp, 'password') }, null, 2), { mode: 0o600 });
    keep = true;
    server.unref();
    console.log(`Local provider-config preview retained: ${base}/-/admin/pipelines/providers; credentials: ${path.join(output, 'preview.json')}`);
  }
}
main().catch(error => { console.error(error); process.exitCode = 1; }).finally(async () => {
  if (browser) await browser.close();
  if (controller && controller.exitCode === null) {
    const exited = new Promise(resolve => controller.once('exit', resolve));
    controller.kill('SIGTERM');
    const timeout = setTimeout(() => controller.kill('SIGKILL'), 5000);
    await exited;
    clearTimeout(timeout);
  }
  if (!keep) {
    if (server && server.exitCode === null) {
      const exited = new Promise(resolve => server.once('exit', resolve));
      process.kill(-server.pid, 'SIGTERM');
      await exited;
    }
    fs.rmSync(temp, { recursive: true, force: true });
  }
});
