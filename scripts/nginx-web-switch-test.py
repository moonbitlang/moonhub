"""Exercise an authenticated API request and an in-flight response across Nginx reloads."""

from contextlib import ExitStack
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
from pathlib import Path
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request


ROOT = Path(__file__).resolve().parents[1]


def wait_until(predicate):
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.05)
    raise AssertionError('Timed out waiting for the test upstream')


def app(name, finish):
    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            self.send_error(415 if self.path.startswith('/-/ci-source/') else 401)

        def do_PUT(self):
            self.send_error(401)

        def do_GET(self):
            if self.path == '/-/login':
                self.send_response(200)
                self.end_headers()
            elif self.headers.get('Authorization') != 'Bearer fixture':
                self.send_error(401)
            elif self.path == '/api/v3/repos/demo/main?ref=test':
                self.send_response(200)
                self.end_headers()
                self.wfile.write(self.server.backend.encode())
            elif self.path == '/artifact':
                self.send_response(200)
                self.end_headers()
                self.wfile.write(self.server.backend.encode() + b' begin ')
                assert finish.wait(15)
                self.wfile.write(b'end')
            else:
                self.send_error(404)

        def log_message(self, *args):
            pass

    server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    server.backend = name
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    return server


def main():
    with ExitStack() as cleanup:
        temp = Path(cleanup.enter_context(tempfile.TemporaryDirectory()))
        finish = threading.Event()
        primary = app('old', finish)
        bridge = app('new', finish)
        for server in (primary, bridge):
            cleanup.callback(server.server_close)
            cleanup.callback(server.shutdown)
        cleanup.callback(finish.set)
        with socket.socket() as listener:
            listener.bind(('127.0.0.1', 0))
            port = listener.getsockname()[1]
        ca = temp / 'cert.pem'
        key = temp / 'key.pem'
        subprocess.run(['openssl', 'req', '-x509', '-nodes', '-newkey', 'rsa:2048', '-days', '1',
                        '-subj', '/CN=127.0.0.1', '-addext', 'subjectAltName=IP:127.0.0.1',
                        '-keyout', key, '-out', ca], check=True, capture_output=True)
        origin = f'https://127.0.0.1:{port}'
        include = temp / 'upstream.inc'
        include.write_text(f'set $moonhub_web_upstream http://127.0.0.1:{primary.server_port};\n')
        locations = (ROOT / 'deploy/nginx-web-location.conf.example').read_text().replace(
            '/etc/nginx/moonhub-web-upstream.inc', str(include))
        config = temp / 'nginx.conf'
        config_template = f'''
worker_processes 2;
error_log {temp}/nginx.log;
pid {temp}/nginx.pid;
events {{ worker_connections 64; }}
http {{
    access_log off;
    client_body_temp_path {temp}/client_temp;
    proxy_temp_path {temp}/proxy_temp;
    fastcgi_temp_path {temp}/fastcgi_temp;
    uwsgi_temp_path {temp}/uwsgi_temp;
    scgi_temp_path {temp}/scgi_temp;
    map $remote_addr $moonhub_probe_upstream {{
        default "";
        127.0.0.1 $upstream_addr;
    }}
    server {{
        listen 127.0.0.1:{port} ssl;
        ssl_certificate {ca};
        ssl_certificate_key {key};
        {locations}
        ADDITIONAL_LOCATIONS
    }}
}}
'''
        config.write_text(config_template.replace('ADDITIONAL_LOCATIONS', ''))
        executable = shutil.which('nginx')
        assert executable, 'Install Nginx before running the Web cutover test'
        wrapper = temp / 'nginx'
        wrapper.write_text(f'#!/bin/sh\nexec "{executable}" -e stderr -p "{temp}" -c "{config}" "$@"\n')
        wrapper.chmod(0o700)
        command = [str(wrapper), '-g', 'daemon off;']
        nginx = subprocess.Popen(command)
        cleanup.callback(nginx.wait, timeout=10)
        cleanup.callback(nginx.terminate)
        env = {**os.environ, 'PATH': str(temp) + ':' + os.environ['PATH'], 'CURL_CA_BUNDLE': str(ca),
               'MOONHUB_NGINX_WEB_UPSTREAM_FILE': str(include), 'MOONHUB_NGINX_PID_FILE': str(temp / 'nginx.pid'),
               'MOONHUB_HTTP_PORT': str(primary.server_port), 'MOONHUB_WEB_BRIDGE_PORT': str(bridge.server_port),
               'MOONHUB_SERVER': origin, 'MOONHUB_WEB_SWITCH_TIMEOUT': '12'}
        command = [sys.executable, ROOT / 'deploy/nginx-web-switch.py']
        tls = ssl.create_default_context(cafile=str(ca))

        def request(route):
            return urllib.request.urlopen(urllib.request.Request(origin + route, headers={
                'Authorization': 'Bearer fixture',
            }), context=tls, timeout=3)

        def is_serving(backend):
            try:
                with request('/api/v3/repos/demo/main?ref=test') as response:
                    return response.read().decode() == backend
            except OSError:
                return False

        wait_until(lambda: is_serving('old'))
        subprocess.run([*command, 'verify', 'primary'], check=True, env=env)
        with request('/artifact') as stream:
            assert stream.read(10) == b'old begin '
            with subprocess.Popen([*command, 'switch', 'bridge'], env=env) as switch:
                wait_until(lambda: is_serving('new'))
                assert switch.poll() is None, 'The previous proxy worker still has an active request'
                finish.set()
                assert stream.read() == b'end'
                assert switch.wait(timeout=10) == 0
        assert is_serving('new')
        subprocess.run([*command, 'switch', 'primary'], check=True, env=env)
        assert is_serving('old')
        for prefix, probe in [
            ('/api/v3/', 'GET /api/v3/repos/moonhub-probe'),
            ('/-/ci-source/', 'GET /-/ci-source/1/moonhub-probe'),
            ('/-/ci-source/1/moonhub-probe/absent.git/git-upload-pack', 'POST /-/ci-source/1/moonhub-probe'),
        ]:
            pinned_route = f"""location ^~ {prefix} {{
                proxy_pass http://127.0.0.1:{primary.server_port};
                add_header X-MoonHub-Web-Upstream $moonhub_probe_upstream always;
            }}"""
            config.write_text(config_template.replace('ADDITIONAL_LOCATIONS', pinned_route))
            rejected = subprocess.run([*command, 'switch', 'bridge'], env=env, capture_output=True, text=True)
            assert rejected.returncode != 0 and probe in rejected.stderr, rejected.stderr
            config.write_text(config_template.replace('ADDITIONAL_LOCATIONS', ''))
            subprocess.run([*command, 'switch', 'primary'], check=True, env=env)
            assert is_serving('old')
        print('Nginx switched and rolled back authenticated API traffic without interrupting the old response.')


if __name__ == '__main__':
    main()
