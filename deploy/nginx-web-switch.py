"""Switch the production Nginx upstream and wait for its old workers to exit."""

import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile
import time
from urllib.parse import urlsplit


def route(port):
    return f'set $moonhub_web_upstream http://127.0.0.1:{port};\nset $moonhub_web_port {port};\n'


def replace(path, data):
    with tempfile.NamedTemporaryFile(mode='w', dir=path.parent, delete=False) as output:
        temporary = Path(output.name)
        try:
            output.write(data)
            output.flush()
            os.fsync(output.fileno())
            temporary.replace(path)
        finally:
            temporary.unlink(missing_ok=True)


def process_start(pid):
    try:
        return Path(f'/proc/{pid}/stat').read_text().rsplit(')', 1)[1].split()[19]
    except FileNotFoundError:
        return None


def worker_generation(master):
    children = Path(f'/proc/{master}/task/{master}/children').read_text().split()
    workers = {}
    for pid in children:
        start = process_start(pid)
        try:
            command = Path(f'/proc/{pid}/cmdline').read_bytes()
        except FileNotFoundError:
            continue
        if start is not None and command.startswith(b'nginx: worker process'):
            workers[pid] = start
    return workers


def probe(origin, port):
    headers = subprocess.run([
        'curl', '--silent', '--fail', '--max-time', '3', '--noproxy', '*',
        '--connect-to', f'{origin.hostname}:{origin.port or 443}:127.0.0.1:{origin.port or 443}',
        '--dump-header', '-', '--output', '/dev/null',
        origin.geturl() + '/-/deployment-probe',
    ], stdout=subprocess.PIPE, text=True)
    lines = headers.stdout.splitlines()
    return (headers.returncode == 0 and bool(lines) and lines[0].split()[1:2] == ['200'] and
            any(line.lower() == f'x-moonhub-web-port: {port}' for line in lines))


def switch(path, primary, bridge, port, origin, timeout):
    previous = path.read_text()
    if previous not in (route(primary), route(bridge)):
        raise ValueError('Unexpected MoonHub Nginx upstream configuration')
    pid_file = Path(os.environ.get('MOONHUB_NGINX_PID_FILE', '/run/nginx.pid'))
    master = int(pid_file.read_text())
    if master <= 1 or not Path(f'/proc/{master}/cmdline').read_bytes().startswith(b'nginx: master process'):
        raise ValueError('Cannot identify the Nginx master process')
    master_start = process_start(master)
    if master_start is None:
        raise RuntimeError('Nginx master exited')
    replace(path, route(port))
    try:
        subprocess.run(['nginx', '-t'], check=True)
    except (OSError, subprocess.CalledProcessError):
        replace(path, previous)
        raise
    # Include workers already shutting down from an earlier handoff.
    workers = worker_generation(master)
    if not workers or process_start(master) != master_start:
        replace(path, previous)
        raise RuntimeError('Cannot identify the current Nginx worker generation')
    os.kill(master, signal.SIGHUP)
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if process_start(master) != master_start:
            raise RuntimeError('Nginx master changed during the upstream switch')
        if probe(origin, port) and all(process_start(pid) != start for pid, start in workers.items()):
            print(f'Nginx routes MoonHub to loopback port {port}; earlier workers have exited.', flush=True)
            return
        time.sleep(1)
    raise RuntimeError(f'Timed out verifying the upstream on port {port} or draining earlier requests')


def main():
    operation, target = sys.argv[1:]
    path = Path(os.environ['MOONHUB_NGINX_WEB_UPSTREAM_FILE'])
    primary = int(os.environ['MOONHUB_HTTP_PORT'])
    bridge = int(os.environ['MOONHUB_WEB_BRIDGE_PORT'])
    origin = urlsplit(os.environ['MOONHUB_SERVER'])
    timeout = int(os.environ.get('MOONHUB_WEB_SWITCH_TIMEOUT', '300'))
    if (not path.is_absolute() or path.is_symlink() or not path.is_file() or
            not (1 <= primary <= 65535 and 1 <= bridge <= 65535 and primary != bridge) or
            not 1 <= timeout <= 1800 or origin.scheme != 'https' or
            not re.fullmatch(r'[a-zA-Z0-9.-]+', origin.hostname or '') or
            origin.username is not None or origin.path or origin.query or origin.fragment):
        raise ValueError('Invalid MoonHub Nginx upstream settings')
    port = {'primary': primary, 'bridge': bridge}[target]
    if operation == 'verify':
        if path.read_text() != route(port) or not probe(origin, port):
            raise RuntimeError(f'MoonHub Nginx upstream on port {port} is not active')
    elif operation == 'switch':
        switch(path, primary, bridge, port, origin, timeout)
    else:
        raise ValueError('Expected verify or switch')


if __name__ == '__main__':
    try:
        main()
    except (OSError, KeyError, ValueError, RuntimeError, subprocess.CalledProcessError) as error:
        sys.exit(f'MoonHub Web routing: {error}')
