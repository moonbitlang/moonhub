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


PROBES = (
    ('GET', '/-/login', 200),
    ('GET', '/api/v3/repos/moonhub-probe/absent/actions/runs/1/jobs', 401),
    ('GET', '/-/runner-api/v1/attempts/1/source', 401),
    ('GET', '/-/ci-source/1/moonhub-probe/absent.git/info/refs?service=git-upload-pack', 401),
    ('POST', '/-/ci-source/1/moonhub-probe/absent.git/git-upload-pack', 415),
    ('POST', '/-/runner-api/v1/attempts/1/heartbeat', 401),
    ('POST', '/-/runner-api/v1/attempts/1/logs', 401),
    ('POST', '/twirp/github.actions.results.api.v1.ArtifactService/CreateArtifact', 401),
    ('POST', '/twirp/github.actions.results.api.v1.CacheService/CreateCacheEntry', 401),
    ('GET', '/-/artifact-blobs/1', 401),
    ('PUT', '/-/artifact-blobs/1?comp=block', 401),
    ('POST', '/api/v3/repos/moonhub-probe/absent/releases/1/assets', (401, 422)),
    ('POST', '/-/api/v1/repos/moonhub-probe/absent/releases/1/assets', 401),
)


def route(port):
    return f'set $moonhub_web_upstream http://127.0.0.1:{port};\n'


def sync_dir(path):
    directory = os.open(path, os.O_RDONLY)
    try:
        os.fsync(directory)
    finally:
        os.close(directory)


def replace(path, data):
    with tempfile.NamedTemporaryFile(mode='w', dir=path.parent, delete=False) as output:
        temporary = Path(output.name)
        try:
            output.write(data)
            output.flush()
            os.fsync(output.fileno())
            temporary.replace(path)
            sync_dir(path.parent)
        finally:
            temporary.unlink(missing_ok=True)


def process_info(path):
    try:
        fields = (path / 'stat').read_text().rsplit(')', 1)[1].split()
        return int(fields[1]), fields[19]
    except (FileNotFoundError, ProcessLookupError):
        return None


def workers_use_generation(master, generation):
    workers = 0
    for process in Path('/proc').iterdir():
        if not process.name.isdecimal():
            continue
        info = process_info(process)
        if info is None or info[0] != master:
            continue
        try:
            command = (process / 'cmdline').read_bytes()
            if command.startswith((b'nginx: cache manager process', b'nginx: cache loader process')):
                continue
            # A newly forked child may still have the master's process title.
            if not command.startswith(b'nginx: worker process'):
                if command and process_info(process) == info:
                    return False
                continue
            current = False
            for fd in (process / 'fd').iterdir():
                try:
                    stat = fd.stat()
                except FileNotFoundError:
                    continue
                if (stat.st_dev, stat.st_ino) == generation:
                    current = True
                    break
        except (FileNotFoundError, ProcessLookupError):
            continue
        if process_info(process) != info:
            continue
        if not current:
            return False
        workers += 1
    return workers > 0


def probe(origin, port, method, path, status):
    headers = subprocess.run([
        'curl', '--disable', '--silent', '--max-time', '3', '--noproxy', '*',
        '--connect-to', f'{origin.hostname}:{origin.port or 443}:127.0.0.1:{origin.port or 443}',
        '--request', method, '--dump-header', '-', '--output', '/dev/null',
        origin.geturl() + path,
    ], stdout=subprocess.PIPE, text=True)
    lines = headers.stdout.splitlines()
    expected = status if isinstance(status, tuple) else (status,)
    return (headers.returncode == 0 and bool(lines) and lines[0].split()[1:2] in [[str(code)] for code in expected] and
            any(line.lower() == f'x-moonhub-web-upstream: 127.0.0.1:{port}' for line in lines))


def read_route(path, primary, bridge):
    data = path.read_text()
    for port in (primary, bridge):
        if data == route(port):
            return port
        prefix = route(port) + 'location = /-/deployment-generation { internal; access_log "' + str(path) + '.generation-'
        if data.startswith(prefix) and re.fullmatch(r'[a-z0-9_]+" combined if=0; return 404; }\n', data[len(prefix):]):
            return port
    raise ValueError('Unexpected MoonHub Nginx upstream configuration')


def switch(path, port, origin, timeout):
    previous = path.read_text()
    pid_file = Path(os.environ.get('MOONHUB_NGINX_PID_FILE', '/run/nginx.pid'))
    master = int(pid_file.read_text())
    master_path = Path(f'/proc/{master}')
    if master <= 1 or not (master_path / 'cmdline').read_bytes().startswith(b'nginx: master process'):
        raise ValueError('Cannot identify the Nginx master process')
    master_info = process_info(master_path)
    if master_info is None:
        raise RuntimeError('Nginx master exited')
    # This log is never written. Its descriptor identifies the configuration
    # inherited by a worker, including workers respawned during reload.
    with tempfile.NamedTemporaryFile(prefix=path.name + '.generation-', dir=path.parent, delete=False) as marker:
        generation_path = Path(marker.name)
        stat = os.fstat(marker.fileno())
        generation = stat.st_dev, stat.st_ino
    marker_location = f'location = /-/deployment-generation {{ internal; access_log "{generation_path}" combined if=0; return 404; }}\n'
    replace(path, route(port) + marker_location)
    try:
        subprocess.run(['nginx', '-t'], check=True, timeout=15)
        if process_info(master_path) != master_info:
            raise RuntimeError('Nginx master changed before the upstream switch')
        os.kill(master, signal.SIGHUP)
    except (OSError, RuntimeError, subprocess.SubprocessError):
        replace(path, previous)
        generation_path.unlink(missing_ok=True)
        raise

    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if process_info(master_path) != master_info:
            raise RuntimeError('Nginx master changed during the upstream switch')
        if probe(origin, port, *PROBES[0]) and workers_use_generation(master, generation):
            for request in PROBES[1:]:
                if not probe(origin, port, *request):
                    method, path, _ = request
                    raise RuntimeError(f'{method} {path} did not verify upstream port {port}')
            for old in path.parent.glob(path.name + '.generation-*'):
                if old != generation_path:
                    old.unlink()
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
    if (not path.is_absolute() or not re.fullmatch(r'[a-zA-Z0-9_./-]+', str(path)) or
            path.is_symlink() or not path.is_file() or
            not (1 <= primary <= 65535 and 1 <= bridge <= 65535 and primary != bridge) or
            not 1 <= timeout <= 1800 or origin.scheme != 'https' or
            not re.fullmatch(r'[a-zA-Z0-9.-]+', origin.hostname or '') or
            origin.username is not None or origin.path or origin.query or origin.fragment):
        raise ValueError('Invalid MoonHub Nginx upstream settings')
    port = {'primary': primary, 'bridge': bridge}[target]
    installed = read_route(path, primary, bridge)
    if operation == 'verify':
        if installed != port or not all(probe(origin, port, *request) for request in PROBES):
            raise RuntimeError(f'MoonHub Web routes do not use the upstream on port {port}')
    elif operation == 'switch':
        switch(path, port, origin, timeout)
    else:
        raise ValueError('Expected verify or switch')


if __name__ == '__main__':
    try:
        main()
    except (OSError, KeyError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
        sys.exit(f'MoonHub Web routing: {error}')
