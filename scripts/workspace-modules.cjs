// Dependency order is also the Mooncakes publication order.
const dependencies = {
  core: [],
  domain: ['core'],
  api: ['core'],
  diff_protocol: [],
  io: [],
  runner_protocol: ['core'],
  runner_runtime: ['runner_protocol', 'io'],
  runner: ['runner_protocol', 'runner_runtime', 'io'],
  cli: ['core', 'domain', 'api', 'diff_protocol', 'io'],
  server: ['core', 'domain', 'api', 'diff_protocol', 'io', 'runner_protocol', 'runner_runtime', 'runner'],
};
const modules = Object.fromEntries(Object.keys(dependencies).map(key => {
  const directory = key === 'cli' ? 'moonhub' : 'moonhub_' + key;
  return [key, { directory, name: 'hackwaly/' + directory }];
}));
const { server, ...published } = modules;
const directories = Object.values(modules).map(module => module.directory);
module.exports = { modules, published, directories, dependencies };
