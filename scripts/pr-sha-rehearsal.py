"""Run the offline PR cutover on synthetic data inside a private PostgreSQL 16 cluster."""
import argparse
from contextlib import contextmanager
from difflib import unified_diff
from http.client import HTTPConnection
import json
import os
from pathlib import Path
import secrets
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from urllib.parse import urlencode

ROOT = Path(__file__).resolve().parents[1]
SERVER = '_build/native/debug/build/hackwaly/moonhub_server/moonhub_server.exe'
REFS = [sys.executable, ROOT / 'scripts/pr-sha-refs.py']
PREFLIGHT = (ROOT / 'db/postgres/preflight-87-to-88.sql').read_text()
ENV = dict(PATH=os.environ['PATH'], LC_ALL='C.UTF-8', GIT_CONFIG_NOSYSTEM='1',
           GIT_CONFIG_GLOBAL=os.devnull, GIT_AUTHOR_NAME='Fixture', GIT_COMMITTER_NAME='Fixture',
           GIT_AUTHOR_EMAIL='test@example.invalid', GIT_COMMITTER_EMAIL='test@example.invalid')
NAMES = ['east', 'west']


def run(*args, data='', cwd=ROOT, failure=None):
    p = subprocess.run(args, input=data, text=True, cwd=cwd, env=ENV, capture_output=True)
    if failure is not None:
        if p.returncode and failure in p.stderr + p.stdout:
            return p.stdout
        raise RuntimeError(f'Expected failure containing {failure!r}: {p.stderr}')
    if p.returncode:
        raise RuntimeError(f'{args[0]} failed: {p.stderr}{p.stdout[-500:]}')
    return p.stdout


def check(actual, expected):
    if actual != expected:
        raise AssertionError(f'{str(actual)[:400]} != {str(expected)[:400]}')


@contextmanager
def cluster(tmp):
    # Keep both client and server environments independent of configured databases.
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        port = sock.getsockname()[1]
    ENV.update(PGHOST=str(tmp), PGPORT=str(port), PGUSER='fixture')
    password = secrets.token_hex(24)
    (tmp / 'password').write_text(password)
    run('initdb', '-D', tmp / 'pg', '-U', 'fixture', '--pwfile', tmp / 'password',
        '--auth-host=scram-sha-256', '--auth-local=trust', '--locale=C.UTF-8', '-E', 'UTF8')
    ctl = ['pg_ctl', '-D', tmp / 'pg', '-w']
    run(*ctl, '-l', tmp / 'pg.log', '-o',
        f'-h 127.0.0.1 -p {port} -k {tmp} -c fsync=on -c max_locks_per_transaction=512', 'start')
    try:
        check(sql('postgres', 'SHOW fsync'), 'on')
        check(int(sql('postgres', 'SHOW server_version_num')) // 10000, 16)
        for db in ['original', 'fresh', 'quiet', 'restored', 'probe']:
            if db != 'probe':
                run('createdb', db)
            (tmp / (db + '.json')).write_text(json.dumps(dict(
                database=db, host='127.0.0.1', port=port, user='fixture', tls=False, password=password)))
        yield
    finally:
        run(*ctl, 'stop', '-m', 'fast')


def sql(db, query):
    return run('psql', '-XqAt', '-v', 'ON_ERROR_STOP=1', '-d', db, data=query).strip()


def git(repo, *args, data=''):
    return run('git', '-c', 'core.hooksPath=/dev/null', '--git-dir', repo, *args, data=data).strip()


def seed(root):
    candidates = {}
    statements = ["""
        INSERT INTO "user" (name_key, display_name, password_hash)
        SELECT 'user'||i, 'User '||i, 'disabled' FROM generate_series(1,4) i;
    """]
    for index, owner in enumerate(NAMES, 1):
        repo = root / owner / 'demo.git'
        run('git', 'init', '-q', '--bare', '-b', 'main', repo)
        statements.append(f"""
            INSERT INTO team (name_key, display_name, kind) VALUES ('{owner}', '{owner}', 'org');
            INSERT INTO team_member (team_id, user_id, role)
            SELECT {index}, i, 'owner' FROM generate_series(1,4) i;
            INSERT INTO repository (team_id, name, default_branch) VALUES ({index}, 'demo', 'main');
        """)
        base = git(repo, 'commit-tree', git(repo, 'mktree'), '-m', owner)
        refs = [f'create refs/heads/main {base}']
        for number in range(1, 5):
            mr = (index - 1) * 4 + number
            target = 'release' if number == 4 else 'main'
            status = 'merged' if number == 4 else 'open'
            statements.append(f"""
                INSERT INTO merge_request (repository_id, number, author_id, title, source_branch,
                    target_branch, draft, status, current_version, edit_version)
                VALUES ({index}, {number}, 1, 'Fixture', 'topic{number}', '{target}',
                    {number == 3}, '{status}', 3, 7);
            """)
            for version in range(1, 4):
                body = f'{owner} PR {number} change {version}'
                blob = git(repo, 'hash-object', '-w', '--stdin', data=body)
                tree = git(repo, 'mktree', data=f'100644 blob {blob}\tfixture\n')
                # Disjoint tips make old revisions dependent on the migrated pins.
                head = git(repo, 'commit-tree', tree, '-p', base, '-m', body)
                prefix = f'refs/moonhub/mr/{mr}/{version}'
                for suffix, sha in [('source', head), ('target', base), ('tree', tree)]:
                    refs.append(f'create {prefix}/{suffix} {sha}')
                statements.append(f"""
                    INSERT INTO merge_revision (merge_request_id, version, source_sha,
                        target_sha, base_sha, merge_tree, target_branch)
                    VALUES ({mr}, {version}, '{head}', '{base}', '{base}', '{tree}', '{target}');
                """)
                # PR 1 has no checks. PR 2 has a previous attempt whose check
                # cleared run_number, and a completed check still bound to a run.
                if (number, version) in [(1, 1), (1, 3), (2, 1), (2, 2)]:
                    candidate = git(repo, 'commit-tree', tree, '-p', base, '-p', head, '-m', body)
                    candidates[owner, number, version] = candidate
                    refs.append(f'create {prefix}/candidate {candidate}')
                    if number == 2:
                        statements.append(f"""
                            WITH checked AS (
                                INSERT INTO merge_check (merge_request_id, version, generation,
                                    workflow_path, requested_by_user_id, state, run_number)
                                VALUES ({mr}, {version}, 1, 'ci.yml', 1,
                                    '{"error" if version == 1 else "completed"}',
                                    {"NULL" if version == 1 else version}) RETURNING id
                            )
                            INSERT INTO pipeline_run (repository_id, number, requested_by_user_id,
                                workflow_path, workflow_name, source_branch, commit_sha, source_ref,
                                definition_version, workflow_source, definition_json, status, conclusion,
                                merge_check_id)
                            SELECT {index}, {version}, 1, 'ci.yml', 'CI', 'topic2', '{candidate}',
                                'refs/moonhub/runs/{mr}/{version}', 1, '', '{{}}', 'completed', 'success',
                                id FROM checked;
                        """)
            refs.append(f'create refs/heads/topic{number} {head}')
            if number == 4:
                refs += [f'create refs/heads/release {head}', f'create refs/moonhub/merges/{mr} {head}']
                statements.append(f"""
                    UPDATE merge_request SET merged_sha='{head}', merged_by_user_id=2 WHERE id={mr};
                    INSERT INTO merge_job (merge_request_id, actor_id, version, status, result_sha)
                    VALUES ({mr}, 2, 3, 'succeeded', '{head}');
                """)
        git(repo, 'update-ref', '--stdin', data='\n'.join(refs) + '\n')
    statements.append("""
        INSERT INTO merge_activity (merge_request_id, actor_id, kind, version, body)
        SELECT id, 1, 'comment', 1, 'Historical note '||id FROM merge_request;
        INSERT INTO merge_review SELECT id, 2, 1, 'approved' FROM merge_request;
        INSERT INTO merge_review SELECT id, 3, 3, 'approved' FROM merge_request;
        INSERT INTO merge_review SELECT id, 4, 2, 'withdrawn' FROM merge_request;
        INSERT INTO merge_execution_approval
        SELECT merge_request_id, 1, source_sha, 2 FROM merge_revision WHERE version=3;
        INSERT INTO merge_check (merge_request_id, version, generation, workflow_path, requested_by_user_id)
        SELECT id, 3, 1, 'ci.yml', 1 FROM merge_request WHERE number=2;
        INSERT INTO merge_job (merge_request_id, actor_id, version)
        SELECT id, 2, 3 FROM merge_request WHERE number=1;
        INSERT INTO merge_queue_entry (merge_request_id, priority)
        SELECT id, 12 FROM merge_request WHERE number=1;
    """)
    sql('original', 'BEGIN;\n' + '\n'.join(statements) + 'COMMIT;')
    return candidates


def migrate(tree, tmp, db, failure=None, plan=None):
    args = [tree / SERVER, 'migrate', '--db', tmp / (db + '.json')]
    if plan:
        proof = tmp / (db + '.evidence')
        run(*REFS, 'verify', plan, '--evidence', proof)
        check(proof.stat().st_mode & 0o777, 0o600)
        args.extend(['--pr-ref-evidence', proof])
    try:
        run(*args, cwd=tree, failure=failure)
    finally:
        if plan:
            proof.unlink()


def inventory(db):
    summary, *rows = map(json.loads, sql(db, PREFLIGHT).splitlines())
    del summary['site']
    del summary['largest_tables']  # A restore repacks storage.
    return summary, rows


def snapshot(db):
    tables = ['collaboration_event', 'collaboration_notification', 'pipeline_workflow_event',
              'webhook_event', 'merge_discussion', 'merge_queue_entry']
    result = {}
    for table in tables:
        result[table] = sql(db, f"SELECT to_jsonb(t) - 'display_anchor' FROM {table} t ORDER BY id")
    return result


def catalog(db):
    # PostgreSQL generates a random psql restrict key on every dump.
    return [s for s in run('pg_dump', '--schema-only', '-d', db).splitlines(True)
            if not s.startswith(('\\restrict ', '\\unrestrict '))]


def normalized_catalog(db):
    # Restore both sides to give new and old views the same alias handling.
    target = db + '_catalog'
    run('createdb', target)
    run('psql', '-Xq', '-v', 'ON_ERROR_STOP=1', '-d', target,
        data=run('pg_dump', '--schema-only', '-d', db))
    return catalog(target)


def verify_catalog(actual, expected):
    diff = list(unified_diff(expected, actual))
    if diff:
        raise AssertionError(''.join(diff[:20]))


def verify_database(db, original, events):
    check(snapshot(db), events)
    check(sql(db, "SELECT version FROM moonhub_schema"), '88')
    check(sql(db, """
        SELECT count(*) FROM merge_activity a JOIN merge_discussion d ON d.id=a.id
        WHERE a.kind='comment' AND a.body='Historical note '||d.merge_request_id
            AND a.merge_request_id=d.merge_request_id AND a.version=d.version AND a.version=1
    """), '8')
    check(sql(db, """
        SELECT count(*), count(*) FILTER (WHERE submitted_at IS NULL),
            count(*) FILTER (WHERE decision='dismissed' AND dismissal_reason='withdrawn'),
            count(*) FILTER (WHERE dismissal_reason='inactive before schema 88')
        FROM merge_review
    """), '32|32|8|8')
    check(sql(db, """
        SELECT count(*)
        FROM merge_review d JOIN merge_legacy_range r ON r.merge_request_id=d.merge_request_id
            AND (d.commit_sha,d.merge_base_sha,d.target_branch)=(r.source_sha,r.base_sha,r.target_branch)
        WHERE (d.user_id, r.version, d.decision) IN ((2,1,'approved'), (3,3,'approved'), (4,2,'dismissed'))
    """), '24')
    check(sql(db, """
        SELECT count(*), count(*) FILTER (WHERE a.target_branch IS NULL),
            count(*) FILTER (WHERE a.target_branch=m.target_branch AND m.status='open' AND NOT m.draft)
        FROM merge_execution_approval a JOIN merge_request m ON a.merge_request_id=m.id
    """), '8|4|4')
    check(sql(db, """
        SELECT count(*) FROM merge_check c JOIN merge_request m ON m.id=c.merge_request_id
        WHERE c.head_sha=m.head_sha AND c.target_sha=m.target_sha AND c.active AND c.run_number IS NULL
    """), '2')
    check(sql(db, """
        SELECT count(*) FILTER (WHERE c.run_number IS NULL AND c.candidate_sha IS NULL),
               count(*) FILTER (WHERE c.run_number=p.number AND c.candidate_sha=p.commit_sha)
        FROM merge_check c JOIN pipeline_run p ON p.merge_check_id=c.id WHERE NOT c.active
    """), '2|2')
    check(sql(db, """
        SELECT count(*), count(*) FILTER (WHERE j.status='pending' AND j.result_sha IS NULL AND j.publication_order IS NULL
            AND q.active AND q.priority=12), count(*) FILTER (WHERE j.status='succeeded'
            AND j.result_sha=m.merged_sha)
        FROM merge_job j JOIN merge_request m ON j.merge_request_id=m.id
        LEFT JOIN merge_queue_entry q USING (merge_request_id)
        WHERE j.expected_head_sha=m.head_sha AND j.expected_target_branch=m.target_branch
            AND j.expected_edit_version=7 AND j.actor_id=2
    """), '2|0|2' if db == 'quiet' else '4|2|2')
    rows = sql(db, """
        SELECT m.id,r.version,r.source_sha,r.target_sha,r.base_sha,r.merge_tree,r.target_branch
        FROM merge_range_history r JOIN merge_request m ON m.id=r.merge_request_id
        WHERE r.priority=2 AND (r.version<>3 OR (m.head_sha,m.target_sha,m.merge_base_sha,m.merge_tree_sha)
            =(r.source_sha,r.target_sha,r.base_sha,r.merge_tree)) ORDER BY m.id,r.version
    """)
    check(rows.splitlines(), ['|'.join(str(r[key]) for key in
          ['mr', 'version', 'head', 'base', 'ancestor', 'tree', 'branch']) for r in original])


def git_inventory(root):
    return [git(root / owner / 'demo.git', 'show-ref') for owner in NAMES]


def race_update(repo, lock, *command):
    # Inject a real lock after the all-repository scan, at the second repo's
    # update-ref. Keep the production migration free of fault injection flags.
    with tempfile.TemporaryDirectory() as directory:
        shim = Path(directory) / 'git'
        path = ENV['PATH']
        # The migration runs Git with a clean environment. Embed only fixture
        # paths in the shim and pass through the original stdin and arguments.
        shim.write_text(f"""#!{sys.executable}
import os
from pathlib import Path
import sys
if '--git-dir=' + {str(repo)!r} in sys.argv and 'update-ref' in sys.argv:
    lock = Path({str(lock)!r})
    lock.parent.mkdir(parents=True, exist_ok=True)
    lock.touch(exist_ok=False)
os.execv({shutil.which('git', path=path)!r}, sys.argv)
""")
        shim.chmod(0o700)
        ENV['PATH'] = directory + os.pathsep + path
        try:
            run(*command, failure='cannot lock ref')
            check(lock.exists(), True)
        finally:
            ENV['PATH'] = path
            lock.unlink(missing_ok=True)


def interrupt(manifest, action):
    first, second = json.loads(manifest.read_text())['repositories'].items()
    field = 'new' if action == 'create' else 'old'
    lock = Path(second[0]) / (next(iter(second[1][field])) + '.lock')
    race_update(second[0], lock, *REFS, action, manifest)
    for (path, record), completed in [(first, True), (second, False)]:
        names = git(path, 'for-each-ref', '--format=%(refname)').splitlines()
        check([ref in names for ref in record[field]],
              [completed == (action == 'create')] * len(record[field]))
    run(*REFS, action, manifest)


def validate_archive(db, tmp, root, rows, candidates):
    for owner in NAMES:
        repo = root / owner / 'demo.git'
        git(repo, 'gc', '--prune=now')
        audit = run(ROOT / SERVER, 'repo-pr-archive', owner + '/demo', '--root', root,
                    '--db', tmp / (db + '.json'))
        check('missing=0 orphaned=0' in audit, True)
        print(db, owner, audit.strip())
        check(git(repo, 'rev-parse', 'refs/pull/1/merge'), candidates[owner, 1, 3])
        objects = git(repo, 'cat-file', '--batch-check', '--batch-all-objects')
        check(candidates[owner, 1, 1] in objects, False)
        for version in [1, 2]:
            sha = candidates[owner, 2, version]
            check(git(repo, 'rev-parse', 'refs/moonhub/archive/' + sha), sha)
            check(git(repo, 'cat-file', '-t', sha), 'commit')
        for r in rows:
            if r['owner'] == owner:
                check(git(repo, 'show', r['head'] + ':fixture'),
                      f"{owner} PR {r['number']} change {r['version']}")


def probe_old_service(tmp, baseline, root, rows):
    # Start workers only on an extra clone with no pending work.
    run('createdb', '-T', 'original', 'probe')
    sql('probe', """
        DELETE FROM merge_queue_entry;
        DELETE FROM merge_job WHERE status='pending';
        UPDATE repository SET visibility='public';
    """)
    repos = tmp / 'probe'
    shutil.copytree(root, repos)
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        port = sock.getsockname()[1]
    env = dict(ENV, MOONHUB_POSTGRES_CONFIG=str(tmp / 'probe.json'),
               MOONHUB_DIFF_WORKER=str(baseline / SERVER).replace(
                   'moonhub_server.exe', 'cmd/moonhub-diff-worker/moonhub-diff-worker.exe'))
    (tmp / 'web-secret').write_text(secrets.token_hex(24))
    with subprocess.Popen([baseline / SERVER, repos, '--assets', ROOT / 'assets',
                           '--host', '127.0.0.1', '--port', str(port), '--root-user', 'root',
                           '--root-password-file', tmp / 'web-secret'], env=env, cwd=baseline,
                          stdin=subprocess.DEVNULL) as server:
        try:
            deadline = time.monotonic() + 20
            while True:
                if server.poll() is not None:
                    raise RuntimeError('schema 87 server exited')
                try:
                    with socket.create_connection(('127.0.0.1', port), timeout=5):
                        break
                except ConnectionRefusedError:
                    if time.monotonic() > deadline:
                        raise
                    time.sleep(0.1)
            secret = (tmp / 'web-secret').read_text()
            cookie = ''
            for path, fields in [
                ('/-/login', dict(name_key='root', password=secret)),
                ('/-/change-password', dict(new_password=secret, confirm_password=secret)),
                ('/east/demo/merge-requests/1?tab=changes&version=1', None),
            ]:
                client = HTTPConnection('127.0.0.1', port, timeout=10)
                try:
                    headers = {'Cookie': cookie} if cookie else {}
                    if fields:
                        headers['Content-Type'] = 'application/x-www-form-urlencoded'
                        client.request('POST', path, urlencode(fields), headers)
                    else:
                        client.request('GET', path, headers=headers)
                    response = client.getresponse()
                    body = response.read().decode()
                    check((path, response.status), (path, 303 if fields else 200))
                    cookie = response.getheader('Set-Cookie', cookie).split(';')[0]
                finally:
                    client.close()
            check(rows[0]['head'][:7] in body, True)
            print('schema 87 Web read passed')
        finally:
            server.terminate()
            try:
                server.wait(timeout=10)
            except subprocess.TimeoutExpired:
                server.kill()


def policy_drill(tmp, root, candidates):
    """Exercise all migration decisions without modifying the backup fixture."""
    run('createdb', '-T', 'original', 'policy')
    config = json.loads((tmp / 'original.json').read_text())
    (tmp / 'policy.json').write_text(json.dumps(dict(config, database='policy')))
    repos = tmp / 'policy'
    shutil.copytree(root, repos)
    ENV.update(MOONHUB_POSTGRES_CONFIG=str(tmp / 'policy.json'), MOONHUB_REPO_ROOT=str(repos))
    statements = []
    for repo_id, owner in enumerate(NAMES, 1):
        mr = 1 if repo_id == 1 else 5
        candidate = candidates[owner, 1, 3]
        statements.append(f"""
            INSERT INTO branch_rule(repository_id,branch) VALUES ({repo_id},'main');
            INSERT INTO branch_required_check(repository_id,branch,workflow_path)
              VALUES ({repo_id},'main','legacy.yml');
            INSERT INTO merge_check (merge_request_id,version,generation,workflow_path,state,requested_by_user_id)
              VALUES ({mr},3,1,'pending.yml','pending',2), ({mr},3,1,'revoked.yml','pending',1);
        """)
        for number, result in enumerate(['success', 'failure', 'cancelled', 'timed_out',
                                         'queued', 'running', 'legacy', 'stale'], 10):
            state = result if result in ('running', 'queued') else 'completed'
            conclusion = 'success' if result in ('legacy', 'stale') else result
            value = f"'{conclusion}'" if state == 'completed' else 'NULL'
            statements.append(f"""
                WITH checked AS (
                    INSERT INTO merge_check (merge_request_id,version,generation,workflow_path,
                        requested_by_user_id,state,conclusion,run_number)
                    VALUES ({mr},3,1,'{result}.yml',2,'{state}',coalesce({value},''),{number})
                    RETURNING id,workflow_path
                )
                INSERT INTO pipeline_run (repository_id,number,requested_by_user_id,workflow_path,
                    workflow_name,source_branch,commit_sha,source_ref,definition_version,
                    workflow_source,definition_json,status,conclusion,merge_check_id)
                SELECT {repo_id},{number},2,workflow_path,'CI','topic1','{candidate}',
                    'refs/moonhub/pipelines/mr-'||id,{1 if result == 'legacy' else 10},
                    '', '{{}}','{state}',{value},id FROM checked;
            """)
        statements.append(f"""
            INSERT INTO pipeline_run (repository_id,number,requested_by_user_id,workflow_path,
                workflow_name,source_branch,commit_sha,source_ref,definition_version,workflow_source,
                definition_json,status,conclusion,merge_check_id,public_run_id,run_attempt)
            SELECT repository_id,18,2,workflow_path,'CI','topic1',commit_sha,source_ref||'-retry',10,
                '', '{{}}','completed','failure',merge_check_id,id,2
            FROM pipeline_run WHERE repository_id={repo_id} AND number=17;
        """)
    statements.append("""
        DELETE FROM merge_queue_entry WHERE merge_request_id=5;
        INSERT INTO merge_queue_group (entry_id,base_sha,parent_sha,head_sha,head_ref,deadline)
          SELECT id,'base','parent','head','ref',1 FROM merge_queue_entry;
        INSERT INTO repository(team_id,name,ready) VALUES (1,'failed',false),(2,'pending',false);
        INSERT INTO repository_job(repository_id,requested_by_user_id,status,source_kind)
          SELECT id,1,name,'external' FROM repository WHERE NOT ready;
    """)
    sql('policy', '\n'.join(statements))
    repo = repos / 'east/demo.git'
    git(repo, 'update-ref', 'refs/pull/1/head', git(repo, 'rev-parse', 'topic1'))
    git(repo, 'update-ref', 'refs/pull/1/merge', git(repo, 'rev-parse', 'main'))
    before = git_inventory(repos)
    events = snapshot('policy')
    runs = sql('policy', 'SELECT to_jsonb(p) FROM pipeline_run p ORDER BY id')
    report = json.loads(run(*REFS, 'preflight'))
    check((report['migratable'], report['skipped'], report['archive_refs']), (2, 2, 2))
    check(report['ci'], dict(history=4, verified=12, reapprove=6, pending=2, waiting=2))
    check(git_inventory(repos), before)
    check((repos / '.pr-sha-88.json').exists(), False)
    migrate(ROOT, tmp, 'policy', failure='--pr-ref-evidence')
    run(*REFS, 'upgrade')
    run(*REFS, 'upgrade')
    check(sql('policy', 'SELECT to_jsonb(p) FROM pipeline_run p ORDER BY id'), runs)
    check(sql('policy', """
        SELECT count(*) FROM merge_check c JOIN merge_request m ON m.id=c.merge_request_id
        JOIN pipeline_run p ON p.merge_check_id=c.id AND p.number=c.run_number
        WHERE c.active AND c.candidate_sha=p.commit_sha AND m.test_merge_sha=p.commit_sha
          AND c.state=p.status AND c.conclusion=coalesce(p.conclusion,'')
    """), '12')
    check(sql('policy', """
        SELECT count(*) FILTER (WHERE active AND requires_explicit_approval AND state='awaiting_approval'),
               count(*) FILTER (WHERE active AND state='pending'),
               count(*) FILTER (WHERE active AND workflow_path IN ('legacy.yml','stale.yml','revoked.yml')
                   AND run_number IS NULL AND last_error LIKE '%approve%')
        FROM merge_check
    """), '8|2|6')
    check(sql('policy', "SELECT count(*) FROM merge_job WHERE status='failed'"), '2')
    check(sql('policy', 'SELECT active FROM merge_queue_entry'), 'f')
    check(sql('policy', 'SELECT state FROM merge_queue_group'), 'obsolete')
    check(sql('policy', 'SELECT status FROM repository_job ORDER BY status'), 'failed\npending')
    for table, value in snapshot('policy').items():
        if table != 'merge_queue_entry':
            check(value, events[table])
    check(git(repo, 'rev-parse', 'refs/moonhub/imported/pull/1/merge'), git(repo, 'rev-parse', 'main'))
    check(git(repo, 'rev-parse', 'refs/pull/1/merge'), candidates['east', 1, 3])
    ENV.update(MOONHUB_POSTGRES_CONFIG=str(tmp / 'original.json'), MOONHUB_REPO_ROOT=str(root))
    print('CI preservation, quarantine, merge locks and reservation preflight passed')


def deployment_drill(tmp):
    """Exercise the image's upgrade command with real Git and PostgreSQL."""
    root = tmp / 'repos'
    journal = root / '.pr-sha-88.json'
    (tmp / 'moonhub').symlink_to(ROOT / SERVER)
    ENV.update(PATH=str(tmp) + os.pathsep + ENV['PATH'], MOONHUB_REPO_ROOT=str(root),
               MOONHUB_POSTGRES_CONFIG=str(tmp / 'fresh.json'))
    command = [*REFS, 'upgrade', '--timeout-seconds', '60']
    run(*command)
    check(sql('fresh', 'SELECT version FROM moonhub_schema'), '88')
    check(root.exists(), False)
    ENV['MOONHUB_POSTGRES_CONFIG'] = str(tmp / 'original.json')
    sql('original', 'CREATE TABLE moonhub_schema(version BIGINT PRIMARY KEY); INSERT INTO moonhub_schema VALUES(87);')
    for file in ['schema', 'time', 'objects']:
        sql('original', (ROOT / f'db/postgres/{file}.sql').read_text())
    candidates = seed(root)
    before, rows = inventory('original')
    events = snapshot('original')
    original = git_inventory(root)
    repo = root / NAMES[1] / 'demo.git'
    git(repo, 'update-ref', 'refs/moonhub/imported/pull/1/head', rows[-1]['head'])
    run(*REFS, 'preflight', failure='ref collision')
    git(repo, 'update-ref', '-d', 'refs/moonhub/imported/pull/1/head')
    check(git_inventory(root), original)
    check(journal.exists(), False)

    policy_drill(tmp, root, candidates)

    # Kill progress after the first repository, then fail the database
    # transaction and finally interrupt cleanup after the database commit.
    lock = repo / 'refs/pull/1/head.lock'
    lock.parent.mkdir(parents=True, exist_ok=True)
    for blocker in (lock, repo / 'packed-refs.lock'):
        blocker.touch()
        for operation in ([*REFS, 'preflight'], command):
            run(*operation, failure=str(blocker))
            check(journal.exists(), False)
            check(git_inventory(root), original)
            check(inventory('original'), (before, rows))
            check(blocker.exists(), True)
        blocker.unlink()
    run(*REFS, 'preflight')
    race_update(repo, lock, *command)
    check(journal.exists(), True)
    check(git_inventory(root)[1], original[1])
    check(git_inventory(root)[0] != original[0], True)
    partial = git_inventory(root)
    ENV['MOONHUB_POSTGRES_CONFIG'] = str(tmp / 'fresh.json')
    run(*command, failure='belongs to another database')
    ENV['MOONHUB_POSTGRES_CONFIG'] = str(tmp / 'original.json')
    sql('original', 'UPDATE merge_request SET draft=true WHERE id=1')
    run(*command, failure='inventory changed')
    sql('original', 'UPDATE merge_request SET draft=false WHERE id=1')
    check(git_inventory(root), partial)
    sql('original', 'ALTER TABLE moonhub_schema ADD CONSTRAINT stop_cutover CHECK (version=87)')
    run(*command, failure='Database')
    check(inventory('original'), (before, rows))
    sql('original', 'ALTER TABLE moonhub_schema DROP CONSTRAINT stop_cutover')
    lock = repo / 'refs/moonhub/mr/5/1/source.lock'
    lock.touch()
    run(*command, failure='cleanup blocked by Git lock')
    check(inventory('original'), (before, rows))
    lock.unlink()
    race_update(repo, lock, *command)
    check(sql('original', 'SELECT version FROM moonhub_schema'), '88')
    check(journal.exists(), True)
    git(root / NAMES[0] / 'demo.git', 'gc', '--prune=now')
    run(*command)
    check(journal.exists(), False)
    finished = git_inventory(root)
    for row in rows:
        if row['version'] == row['current']:
            repo = root / row['owner'] / 'demo.git'
            check(git(repo, 'rev-parse', f"refs/pull/{row['number']}/head"), row['head'])
    run(*command)
    check(git_inventory(root), finished)
    verify_database('original', rows, events)
    validate_archive('original', tmp, root, rows, candidates)
    print('Deployment migration and recovery passed')


def drill(tmp, baseline):
    root = tmp / 'git'
    migrate(baseline, tmp, 'original')
    migrate(ROOT, tmp, 'fresh')
    candidates = seed(root)
    before, rows = inventory('original')
    check((before['requests'], before['revisions'], before['pending_jobs']), (8, 24, 2))
    check((before['reviews'], before['grants'], before['checks'], before['discussions']), (24, 8, 6, 8))
    print('inventory', before)
    events = snapshot('original')
    print('rows', {key: len(value.splitlines()) for key, value in events.items()})
    refs = git_inventory(root)
    start = time.monotonic()
    backup = tmp / 'backup.dump'
    run('pg_dump', '-Fc', '-f', backup, 'original')
    shutil.copytree(root, tmp / 'git-copy')
    print('backup seconds', round(time.monotonic() - start, 3))

    normalized = normalized_catalog('fresh')
    run('pg_restore', '-e', '-d', 'quiet', backup)
    check(inventory('quiet'), (before, rows))
    sql('quiet', "DELETE FROM merge_queue_entry; DELETE FROM merge_job WHERE status='pending';")
    quiet = tmp / 'quiet.plan'
    shutil.copytree(root, tmp / 'quiet-repos')
    ENV['MOONHUB_POSTGRES_CONFIG'] = str(tmp / 'quiet.json')
    run(*REFS, 'plan', quiet, '--root', tmp / 'quiet-repos', data=sql('quiet', PREFLIGHT))
    run(*REFS, 'create', quiet)
    migrate(ROOT, tmp, 'quiet', plan=quiet)
    run(*REFS, 'cleanup', quiet)
    verify_catalog(normalized_catalog('quiet'), normalized)
    verify_database('quiet', rows, dict(events, merge_queue_entry=''))

    plan = tmp / 'original.plan'
    data = sql('original', PREFLIGHT)
    repo = root / NAMES[0] / 'demo.git'
    ENV['MOONHUB_POSTGRES_CONFIG'] = str(tmp / 'original.json')
    git(repo, 'update-ref', 'refs/moonhub/imported/pull/1/head', rows[2]['head'])
    run(*REFS, 'plan', plan, '--root', root, data=data, failure='ref collision')
    git(repo, 'update-ref', '-d', 'refs/moonhub/imported/pull/1/head', rows[2]['head'])
    missing = [json.loads(line) for line in data.splitlines()]
    missing[1]['ancestor'] = 'a' * 40
    run(*REFS, 'plan', plan, '--root', root, data='\n'.join(map(json.dumps, missing)), failure='missing')
    run(*REFS, 'plan', plan, '--root', root, data=data)
    entries = json.loads(plan.read_text())['repositories'].values()
    counts = {k: sum(len(x[k]) for x in entries) for k in ['old', 'new', 'objects', 'receipts']}
    check(counts, dict(old=80, new=80, objects=58, receipts=2))
    print('refs', counts)
    interrupt(plan, 'create')
    run(*REFS, 'verify', plan)
    sql('original', 'ALTER TABLE moonhub_schema ADD CONSTRAINT stop_cutover CHECK (version=87)')
    sql('original', 'UPDATE merge_request SET draft=true WHERE id=1')
    migrate(ROOT, tmp, 'original', failure='frozen inventory', plan=plan)
    sql('original', 'UPDATE merge_request SET draft=false WHERE id=1')
    migrate(ROOT, tmp, 'original', failure='Database', plan=plan)
    check('stop_cutover' in (tmp / 'pg.log').read_text(), True)
    check(inventory('original'), (before, rows))
    check(snapshot('original'), events)
    sql('original', 'ALTER TABLE moonhub_schema DROP CONSTRAINT stop_cutover')
    run(*REFS, 'rollback', plan)
    check(git_inventory(root), refs)
    migrate(baseline, tmp, 'original')

    probe_old_service(tmp, baseline, root, rows)
    fresh = catalog('fresh')
    for db in ['original', 'restored']:
        ENV['MOONHUB_POSTGRES_CONFIG'] = str(tmp / (db + '.json'))
        if db == 'restored':
            # Recover the two stores together without overwriting the upgraded copy.
            start = time.monotonic()
            root = tmp / 'recovered'
            shutil.copytree(tmp / 'git-copy', root)
            run('pg_restore', '-e', '-d', db, backup)
            migrate(baseline, tmp, db)
            check(git_inventory(root), refs)
            check(inventory(db), (before, rows))
            check(snapshot(db), events)
            print('restore and verify seconds', round(time.monotonic() - start, 3))
            plan = tmp / 'restored.plan'
            run(*REFS, 'plan', plan, '--root', root, data=sql(db, PREFLIGHT))
        start = time.monotonic()
        run(*REFS, 'create', plan)
        run(*REFS, 'verify', plan)
        upgrading = time.monotonic()
        migrate(ROOT, tmp, db, plan=plan)
        run(*REFS, 'rollback', plan, failure='expected original database')
        print(db, 'migrate seconds', round(time.monotonic() - upgrading, 3))
        upgraded = catalog(db)
        if db == 'restored':
            verify_catalog(normalized_catalog(db), normalized)
        else:
            verify_catalog(upgraded, fresh)
        verify_database(db, rows, events)
        run(*REFS, 'verify', plan)
        if db == 'original':
            interrupt(plan, 'cleanup')
        else:
            run(*REFS, 'cleanup', plan)
        run(*REFS, 'verify-clean', plan)
        migrate(ROOT, tmp, db)
        verify_catalog(catalog(db), upgraded)
        verify_database(db, rows, events)
        validate_archive(db, tmp, root, rows, candidates)
        run(*REFS, 'verify-clean', plan)
        print(db, 'cutover and verify seconds', round(time.monotonic() - start, 3))
    check(git_inventory(root), git_inventory(tmp / 'git'))
    print('Offline recovery passed')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    phases = parser.add_mutually_exclusive_group()
    phases.add_argument('--offline-only', action='store_true', help='only run backup and offline recovery')
    phases.add_argument('--workers-only', action='store_true', help='only run the real worker cutover')
    parser.add_argument('baseline', type=Path, nargs='?', help='built schema 87 checkout for the full offline drill')
    args = parser.parse_args()
    if (args.workers_only or args.offline_only) and not args.baseline:
        parser.error('a built schema 87 checkout is required')
    with tempfile.TemporaryDirectory(prefix='pr-rehearsal-', dir='/tmp') as scratch:
        with cluster(Path(scratch)):
            if args.baseline:
                if not args.workers_only:
                    drill(Path(scratch), args.baseline.resolve())
                if not args.offline_only:
                    for db in ['worker', 'worker_restored', 'worker_uncertain']:
                        run('createdb', db)
                    config = json.loads((Path(scratch) / 'fresh.json').read_text())
                    file = Path(scratch) / 'worker.json'
                    file.write_text(json.dumps(dict(config, database='worker')))
                    ENV.update(MOONHUB_TEST_POSTGRES_CONFIG=str(file), HOME=scratch)
                    print(run('node', 'scripts/merge-checks-smoke.cjs', '--upgrade-from', args.baseline.resolve()))
            else:
                deployment_drill(Path(scratch))
