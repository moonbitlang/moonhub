const { randomBytes } = require('node:crypto');

async function enrollVmWorker(api, name, registrationToken) {
  const provider = randomBytes(32).toString('hex');
  const worker = randomBytes(32).toString('hex');
  await api('/providers/register', registrationToken, {
    name, mode: 'vm', provider_token: provider,
    schema: [{ name: 'execution_mode', title: 'Execution mode', help: 'Linux VM.', kind: 'choice',
      required: true, choices: ['linux-vm'], minimum: 0, maximum: 0 }],
    defaults: { execution_mode: 'linux-vm' },
  });
  await api('/providers/sync', provider, {
    controller_id: 'fixture', observed_revision: '1', applied_revision: '1',
    status: 'applied', environment_protocol: 2,
  });
  await api('/workers/register', provider, { key: 'fixture', token: worker });
  await readyVmWorker(api, worker);
  return worker;
}

async function readyVmWorker(api, worker) {
  await api('/workers/sync', worker, {
    state: 'ready', applied_revision: '1', environment_protocol: 2, environments: [],
  });
}

module.exports = { enrollVmWorker, readyVmWorker };
