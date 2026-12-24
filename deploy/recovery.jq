# Inspect is authoritative because a checkout and its image tags may be newer.
def role: .Config.Labels["com.docker.compose.service"];
def binding_allowed($service; $target):
  ($service == "web" and (["/run/secrets/root_password", "/run/secrets/ssh-import", "/run/secrets/workflow_oidc", "/run/secrets/blob_storage", "/run/secrets/storage_aws"] | index($target) != null))
  or (($service == "web" or $service == "ssh") and $target == "/run/secrets/moonhub-postgres");
def mounts($service):
  [.Mounts | to_entries[] | .key as $index | .value |
    if .Type == "volume" and .Destination == "/data" then
      {type: "volume", source: "data", target: .Destination, read_only: (.RW | not)}
    elif .Type == "volume" and .Destination == "/var/lib/moonhub/ssh" and $service == "ssh" then
      {type: "volume", source: "ssh-host-keys", target: .Destination, read_only: (.RW | not)}
    elif .Type == "bind" and binding_allowed($service; .Destination) then
      {type: "bind", source: ("./bindings/" + $service + "-" + ($index | tostring)), target: .Destination, read_only: true}
    else error("Unsupported mount: " + $service + ":" + .Destination) end];
def environment: [.Config.Env[]];
def service($service):
  {image: .Image, entrypoint: .Config.Entrypoint, command: .Config.Cmd,
   environment: environment, user: .Config.User, working_dir: .Config.WorkingDir,
   restart: .HostConfig.RestartPolicy.Name, privileged: .HostConfig.Privileged,
   read_only: .HostConfig.ReadonlyRootfs, init: (.HostConfig.Init // false),
   cgroup_parent: (if (.HostConfig.CgroupParent // "") != "" then .HostConfig.CgroupParent else null end),
   cgroup: (if (.HostConfig.CgroupnsMode // "") != "" then .HostConfig.CgroupnsMode else null end),
   cpus: (if (.HostConfig.NanoCpus // 0) > 0 then (.HostConfig.NanoCpus / 1000000000) else null end),
   mem_limit: (if (.HostConfig.Memory // 0) > 0 then .HostConfig.Memory else null end),
   memswap_limit: (if (.HostConfig.MemorySwap // 0) != 0 then .HostConfig.MemorySwap else null end),
   pids_limit: (if (.HostConfig.PidsLimit // 0) > 0 then .HostConfig.PidsLimit else null end),
   logging: (if (.HostConfig.LogConfig.Type // "") != "" then {driver: .HostConfig.LogConfig.Type, options: .HostConfig.LogConfig.Config} else null end),
   cap_add: .HostConfig.CapAdd, cap_drop: .HostConfig.CapDrop,
   security_opt: .HostConfig.SecurityOpt, volumes: mounts($service),
   stop_grace_period: ((.Config.StopTimeout // 30 | tostring) + "s"),
   ports: [(.HostConfig.PortBindings // {}) | to_entries[] | .key as $port | .value[] |
     {target: ($port | split("/")[0] | tonumber), published: .HostPort, host_ip: .HostIp,
      protocol: ($port | split("/")[1])}],
   networks: (.NetworkSettings.Networks | to_entries | map(
     .key as $name | ($networks[0][] | select(.Name == $name) | .Labels["com.docker.compose.network"]) as $key |
     if $key != "default" then error("Unsupported network: " + $name) else {key: $key, value: {}} end) | from_entries)}
  + (if .Config.Healthcheck then {healthcheck: {
      test: .Config.Healthcheck.Test,
      interval: ((.Config.Healthcheck.Interval // 0 | tostring) + "ns"),
      timeout: ((.Config.Healthcheck.Timeout // 0 | tostring) + "ns"),
      start_period: ((.Config.Healthcheck.StartPeriod // 0 | tostring) + "ns"),
      retries: (.Config.Healthcheck.Retries // 0)}} else {} end)
  | with_entries(select(.value != null));

if (map(role) | sort) != ["ssh", "web"] then
  error("Recovery requires exactly one Web and SSH service pair")
elif ([.[] | select(role == "web" or role == "ssh") | .Mounts[] | select(.Destination == "/data") | .Name] | unique | length) != 1 then
  error("Web and SSH must share one data volume")
else
  {services: ([.[] | . as $container | role as $service |
      {key: $service, value: ($container | service($service))}] | from_entries),
   volumes: ([.[].Mounts[] | select(.Type == "volume") | .Destination as $target |
     if $target == "/data" then {key: "data", value: {}}
     elif $target == "/var/lib/moonhub/ssh" then {key: "ssh-host-keys", value: {}}
     else empty end] | from_entries),
   networks: ($networks[0] | map({key: .Labels["com.docker.compose.network"], value: {}}) | from_entries)}
  | .services.ssh.depends_on = {web: {condition: "service_healthy"}}
  | walk(if type == "string" then gsub("\\$"; "$$") else . end)
end
