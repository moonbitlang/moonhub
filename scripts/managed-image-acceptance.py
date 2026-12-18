#!/usr/bin/env python3
"""Run an isolated real task against an in-container loopback test service."""
import argparse
import json
import secrets
import select
import subprocess
import time


def accept(image, selector, socket=None):
    command = ['docker'] + (['-H', socket] if socket else [])
    name = 'moonhub-image-acceptance-' + secrets.token_hex(8)
    token = secrets.token_hex(32)
    now = str(int(time.time() * 1000))
    script = ('test "$(id -u)" = 10001\ntest "$PPID" = 1\n'
              'test -z "${MOONHUB_PROVIDER_TOKEN:-}"\n'
              'test ! -e /var/run/docker.sock\n'
              'printf "managed-image-step-ok\\n"\nsleep 30 &')
    assignment = {
        'version': 20, 'attempt_id': '1', 'run_id': '1', 'job_id': '1',
        'repository': 'acceptance/local', 'commit_sha': 'a' * 40,
        'lease_until_ms': str(int(now) + 60000), 'server_time_ms': now, 'state': 'leased',
        'job': {
            'id': 'acceptance', 'name': 'Managed image acceptance',
            'runs_on': ['self-hosted', 'linux'], 'timeout_minutes': 1,
            'permissions': {
                'contents': 'SourceOnly', 'actions_read': False, 'pull_requests_write': False,
                'checks_write': False, 'id_token_write': False,
            },
            'dependencies': 'Denied', 'reports': False,
            'variables': {}, 'dispatch_inputs': {}, 'event': {}, 'outputs': {},
            'needs': {}, 'context': {}, 'matrix': {}, 'strategy': {},
            'steps': [{
                'id': 'probe', 'name': 'Real task step', 'timeout_minutes': 0,
                'kind': ['Run', {'run': script, 'shell': 'bash', 'working_directory': '.'}],
                'templates': {}, 'env': {}, 'env_overrides': [], 'secret_env': {},
            }],
        },
    }
    runner = service = None
    try:
        runner = subprocess.Popen(command + ['run', '--rm', '-i', '--name', name,
            '--network', 'none', '--read-only', '--user', '10001:10001', '--cap-drop', 'ALL',
            '--security-opt', 'no-new-privileges', '--pids-limit', '64', '--memory', '512m', '--cpus', '1',
            '--tmpfs', '/tmp:rw,exec,nosuid,nodev,size=64m',
            '--tmpfs', '/workspace:rw,exec,nosuid,nodev,size=128m,uid=10001,gid=10001,mode=0700',
            '--entrypoint', '/bin/sh', image, '-c',
            'while [ ! -f /tmp/acceptance-assignment.json ]; do sleep 0.05; done; '
            'exec /usr/local/bin/moonhub-runner execute --server http://127.0.0.1:18761 '
            '--assignment /tmp/acceptance-assignment.json --allow-http'],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        # Wait only for container creation; the runner's credential read is bounded.
        deadline = time.monotonic() + 4
        while time.monotonic() < deadline:
            result = subprocess.run(command + ['inspect', '-f', '{{.State.Running}}', name],
                                    stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
            if result.returncode == 0 and result.stdout.strip() == 'true':
                break
            time.sleep(0.05)
        else:
            raise ValueError('Acceptance runner container did not start')
        service = subprocess.Popen(command + ['exec', '-i', '--user', '0', name, 'node',
            '/usr/local/lib/moonhub/acceptance/managed-image.cjs', selector],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        service.stdin.write(json.dumps({'token': token}))
        service.stdin.close()
        if not select.select([service.stdout], [], [], 4)[0]:
            raise ValueError('Local acceptance service readiness timed out')
        ready = service.stdout.readline()
        if not ready:
            detail = service.stderr.read(4096).replace(token, '[redacted]').strip()
            raise ValueError('Local acceptance service exited before readiness: ' + detail)
        if json.loads(ready) != {'ready': True}:
            raise ValueError('Unexpected local acceptance service readiness response')
        subprocess.run(command + ['exec', '-i', '--user', '0', name, 'sh', '-eu', '-c',
            'umask 022; cat > /tmp/acceptance-assignment.json.tmp; '
            'mv /tmp/acceptance-assignment.json.tmp /tmp/acceptance-assignment.json'],
            input=json.dumps(assignment), text=True, check=True)
        output, errors = runner.communicate(token + '\n', timeout=80)
        # Docker stops exec processes as PID 1 exits. The service emits its
        # successful assertions before acknowledging the completion request.
        records = [json.loads(line) for line in service.stdout.read().splitlines() if line]
        if runner.returncode or json.loads(output).get('conclusion') != 'success' or not json.loads(output).get('reported') or {'accepted': True, 'selector': selector} not in records:
            raise ValueError('Real image acceptance failed: ' + errors + ' ' + service.stderr.read())
        print('Managed image acceptance passed: ' + selector, flush=True)
    finally:
        subprocess.run(command + ['rm', '-f', name], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        for process in [runner, service]:
            if process:
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--image', required=True)
    parser.add_argument('--selector', required=True, choices=['debian-12', 'ubuntu-22.04', 'ubuntu-24.04'])
    parser.add_argument('--socket')
    args = parser.parse_args()
    accept(args.image, args.selector, args.socket)
