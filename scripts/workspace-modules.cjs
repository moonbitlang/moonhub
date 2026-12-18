// Dependency order is also the Mooncakes publication order.
const dependencies = {
  shared_types: [],
  domain: ['shared_types'],
  api: ['shared_types'],
  diff_protocol: [],
  io: [],
  runner_protocol: ['shared_types'],
  runner_runtime: ['runner_protocol', 'io'],
  runner: ['runner_protocol', 'runner_runtime', 'io'],
  cli: ['shared_types', 'domain', 'api', 'diff_protocol', 'io'],
  server: ['shared_types', 'domain', 'api', 'diff_protocol', 'io', 'runner_protocol', 'runner_runtime', 'runner'],
};
const modules = Object.fromEntries(Object.keys(dependencies).map(key => {
  const directory = key === 'cli' ? 'moonhub' : 'moonhub_' + key;
  return [key, { directory, name: 'hackwaly/' + directory }];
}));
const { server, ...published } = modules;
const directories = Object.values(modules).map(module => module.directory);
module.exports = { modules, published, directories, dependencies };
