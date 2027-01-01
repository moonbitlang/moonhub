"""Inspect schema 84–87 online or migrate PR refs and PostgreSQL under a write freeze."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time


def require(condition, message):
    if not condition:
        raise ValueError(message)


def git(repo, *args, data=None):
    result = subprocess.run(
        ['git', '--no-replace-objects', '--git-dir=' + str(repo),
         '-c', 'core.hooksPath=/dev/null', *args],
        input=data, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False,
        env={'PATH': os.environ['PATH'], 'GIT_CONFIG_NOSYSTEM': '1',
             'GIT_CONFIG_GLOBAL': os.devnull, 'GIT_NO_LAZY_FETCH': '1'},
    )
    require(not result.returncode and not result.stderr,
            f'{repo}: {result.stderr.decode(errors="replace")}')
    return result.stdout


NAMESPACES = ('refs/pull', 'refs/moonhub/mr', 'refs/moonhub/archive', 'refs/moonhub/merges',
              'refs/moonhub/current', 'refs/moonhub/imported', 'refs/moonhub/recovery')


def refs(repo, *, reject_replacements=False):
    result = {}
    for prefix in ('refs', 'refs/moonhub'):
        require(not (Path(repo) / prefix).is_symlink(), f'{repo}: symbolic ref path {prefix}')
    namespaces = (*NAMESPACES, 'refs/replace') if reject_replacements else NAMESPACES
    for line in git(repo, 'for-each-ref', '--format=%(refname) %(objectname) %(symref)',
                    *namespaces, 'refs/moonhub').decode().split('\n'):
        if not line:
            continue
        name, sha, symbolic = line.split(' ', 2)
        if name != 'refs/moonhub' and not any(name == ns or name.startswith(ns + '/') for ns in namespaces):
            continue  # Other internal pins belong to pipelines, releases, etc.
        require(not symbolic, f'{repo}: symbolic ref {name}')
        result[name] = sha
    # Git silently omits dangling symbolic references from for-each-ref.
    for ns in namespaces:
        pending = [Path(repo) / ns]
        while pending:
            path = pending.pop()
            require(not path.is_symlink(), f'{repo}: symbolic ref path {path}')
            if path.is_dir():
                pending.extend(path.iterdir())
            elif path.exists() and not path.name.endswith('.lock'):
                require(str(path.relative_to(repo)) in result, f'{repo}: broken or symbolic ref {path}')
    replacements = [name for name in result if name.startswith('refs/replace/')]
    require(not replacements, f'{repo}: review existing approvals, checks and candidate trees '
            f'before migration with replacement refs: {", ".join(replacements)}')
    return result


def check_objects(repo, objects):
    if not objects:
        return
    for sha in objects:
        require(re.fullmatch(r'[0-9a-f]{40}(?:[0-9a-f]{24})?', sha),
                f'{repo}: invalid full SHA {sha!r}')
    lines = git(repo, 'cat-file', '--batch-check=%(objectname) %(objecttype)',
                data=''.join(s + '\n' for s in objects).encode()).decode().splitlines()
    for (sha, kind), line in zip(objects.items(), lines, strict=True):
        if kind == 'object':
            require(line in [f'{sha} {t}' for t in ('commit', 'tree', 'tag', 'blob')],
                    f'{repo}: missing imported object {sha}')
            continue
        require(line == f'{sha} {kind}', f'{repo}: expected {sha} {kind}, got {line}')


def plan(repo, rows):
    existing = refs(repo, reject_replacements=True)
    old, new, objects, receipts = {}, {}, {}, {}
    seen = set()
    candidates = []
    for row in rows:
        mr, version = row['mr'], row['version']
        require(row['ready'], f'{repo}: repository unavailable')
        if mr is None:
            continue
        receipt = f'refs/moonhub/merges/{mr}'
        if receipt in existing:
            require(row['job'] == 'succeeded' and
                    row['merged'] == row['result'] == existing[receipt],
                    f'{repo}: reconcile publication {receipt} before migration')
            receipts[receipt] = existing[receipt]
        if row['job'] == 'pending':
            require(row['current'] and row['job_version'] == row['current']
                    and row['available'] and row['status'] == 'open' and not row['draft']
                    and row['result'] is None and row['merged'] is None and not row['publishing_batch'],
                    f'{repo}: stale pending job for {mr}')
        if version is None:
            require(row['current'] == 0, f'{repo}: missing comparison for MR {mr}')
            continue
        require(version > 0 and (mr, version) not in seen and row['branch'],
                f'{repo}: ambiguous comparison {mr}/{version}')
        seen.add((mr, version))
        prefix = f'refs/moonhub/mr/{mr}/{version}/'
        current = version == row['current']
        if current:
            require(row['branch'] == row['target'], f'{repo}: stale target for {mr}')
            new[f"refs/pull/{row['number']}/head"] = row['head']
            live = f"refs/moonhub/current/{row['number']}"
            new[live + '/target'] = row['base']
            if row['tree']:
                new[live + '/tree'] = row['tree']
        # Each original range has a legacy link consumer. The merge base is
        # independently pinned so history does not rely on branch reachability.
        for field, suffix in [('head', 'source'), ('base', 'target'),
                              ('ancestor', None), ('tree', 'tree')]:
            sha = row[field]
            if field == 'tree' and not sha:
                continue
            kind = 'tree' if field == 'tree' else 'commit'
            require(objects.setdefault(sha, kind) == kind, f'{repo}: conflicting types {sha}')
            new['refs/moonhub/archive/' + sha] = sha
            # Early revisions stored the merge tree SHA but pinned only source and target.
            if suffix and (suffix != 'tree' or prefix + suffix in existing):
                old[prefix + suffix] = sha
        pin = prefix + 'candidate'
        linked = row['linked_candidates']
        if linked:
            require(linked == [existing.get(pin)], f'{repo}: check candidate mismatch {pin}')
        if pin in existing:
            sha = old[pin] = existing[pin]
            header = git(repo, 'cat-file', '-p', sha).split(b'\n\n', 1)[0].splitlines()
            require(row['tree'] and header and header[0] == ('tree ' + row['tree']).encode() and
                    [h for h in header if h.startswith(b'parent ')] ==
                    [('parent ' + row[k]).encode() for k in ('base', 'head')],
                    f'{repo}: invalid candidate {pin}')
            objects[sha] = 'commit'
            if linked:
                new['refs/moonhub/archive/' + sha] = sha
            if current and row['available'] and row['status'] == 'open' and not row['draft']:
                new[f"refs/pull/{row['number']}/merge"] = sha
                candidates.append(dict(repository=row['repository'], mr=mr, number=row['number'],
                                       comparison=version, generation=row['generation'],
                                       head=row['head'], target=row['base'], ancestor=row['ancestor'],
                                       branch=row['branch'], tree=row['tree'], candidate=sha))
    for row in rows:
        if row['current']:
            require((row['mr'], row['current']) in seen, f'{repo}: missing current comparison')
    external = {k: v for k, v in existing.items() if k.startswith('refs/pull/')}
    imported = {'refs/moonhub/imported/' + k[5:]: v for k, v in external.items()}
    for sha in external.values():
        objects.setdefault(sha, 'object')
    expected = old | receipts | external
    drift = existing.items() ^ expected.items()
    require(not drift, f'{repo}: ref collision or missing legacy ref {sorted(drift)[:10]}')
    check_objects(repo, objects)
    return dict(repository=rows[0]['repository'], old=old, new=new, receipts=receipts,
                external=external, imported=imported, objects=objects, candidates=candidates)


def inventory(stream, root, schema=None, *, online=False):
    summary = json.loads(next(stream))
    require(summary['schema'] in range(84, 88) and (schema is None or summary['schema'] == schema),
            f"unexpected schema {summary['schema']}")
    groups = {}
    requests = set()
    revisions = 0
    ci = dict(history=0, verified=0, waiting=0, pending=0, reapprove=0)
    frozen = hashlib.sha256()
    for line in stream:
        frozen.update(hashlib.sha256(line.rstrip('\n').encode()).digest())
        row = json.loads(line)
        for check in row.get('ci') or []:
            ci[check['disposition']] += 1
        for part in [row['owner'], row['name']]:
            require(part and part not in ('.', '..') and '/' not in part, 'invalid repository path')
        key = row['owner'] + '/' + row['name'] + '.git'
        group = groups.setdefault(key, [])
        require(not group or group[0]['repository'] == row['repository'], 'repository collision')
        group.append(row)
        if row['mr'] is not None:
            requests.add(row['mr'])
        revisions += row['version'] is not None
    require((len(groups), len(requests), revisions) ==
            (summary['repositories'], summary['requests'], summary['revisions']),
            'truncated inventory')
    require(sum(ci.values()) == summary.get('checks', 0), f'truncated check inventory: {summary}')
    plans, skipped, blockers = {}, {}, []
    for key, rows in groups.items():
        repo = root / key
        row = rows[0]
        label = f"{repo} repository={row['repository']} PR={row['mr']}"
        try:
            status = row.get('job_status')
            require(row.get('transfer') is None, f"unfinished transfer to team {row.get('transfer')}")
            require(status != 'running', 'repository job running')
            require(not repo.parent.is_symlink() and not repo.is_symlink(), 'symbolic repository path')
            if not row['ready']:
                require(status in ('pending', 'failed') and row.get('job_kind') in
                        ('local', 'external', 'legacy'), f'unknown job {status}')
                require(not row.get('request_count') and not row.get('revision_count')
                        and all(r['mr'] is None and r['version'] is None for r in rows),
                        'non-ready repository has PR data')
                require(not repo.exists(), 'interrupted publication: repository directory exists')
                skipped[str(repo)] = dict(repository=row['repository'], status=status, kind=row['job_kind'])
                continue
            require(status in (None, 'succeeded'), f'inconsistent ready job {status}')
            require(status is None or row.get('job_kind') in ('local', 'external', 'legacy'),
                    f"unknown job kind {row.get('job_kind')}")
            require(repo.resolve(strict=True) == repo and repo.is_dir(), 'expected repository directory')
            require(git(repo, 'rev-parse', '--is-bare-repository').strip() == b'true',
                    'expected bare repository')
            plans[str(repo)] = plan(repo, rows)
        except (ValueError, OSError) as exc:
            blockers.append(f'{label}: {exc}')
    summary.update(ci=ci, migratable=len(plans), skipped=len(skipped),
                   archive_refs=sum(len(r['external']) for r in plans.values()))
    if any(summary[k] for k in ('unmapped', 'unlinked_runs', 'running_jobs', 'legacy_run_refs')):
        blockers.append(f"unresolved database records: {summary.get('blockers')}")
    require(not blockers, f'preflight failed: {summary}\n' + '\n'.join(blockers))
    pending = []
    for repo, record in plans.items():
        pending.extend(transactions(repo, record, 'create', include_cleanup=True))
    check_locks(pending, online=online)
    return dict(summary=summary, repositories=plans, skipped=skipped, frozen=frozen.hexdigest())


def transactions(repo, record, action, live=None, *, include_cleanup=False):
    # Archive and publish must stay separate even when an upstream head has
    # the same name AND SHA as the local one. Skip identical adjacent states.
    old, new, receipts = record['old'], record['new'], record['receipts']
    before = old | receipts | record['external']
    archived = old | receipts | record['imported']
    both = archived | new
    after = receipts | record['imported'] | new
    states = {'create': [before, archived, both], 'verify': [both],
              'rollback': [both, archived, before], 'cleanup': [both, after],
              'verify-clean': [after]}[action]
    if live is None:
        # Planning already verified the original refs and all objects.
        live = before
    else:
        require(live in states, f'{repo}: unexpected refs during {action}')
        objects = record['objects']
        if live == after and action in ('cleanup', 'verify-clean'):
            retained = set(after.values())
            objects = {sha: kind for sha, kind in objects.items() if sha in retained}
        check_objects(repo, objects)
    for end in states[states.index(live) + 1:]:
        if live != end:
            yield repo, action, live, end
            live = end
    if include_cleanup and both != after:
        yield repo, 'cleanup', both, after


def check_locks(pending, *, online=False):
    locks = {}
    for repo, phase, start, end in pending:
        # update-ref also locks the unchanged refs it verifies.
        for name in start.keys() | end.keys():
            locks.setdefault(Path(repo) / (name + '.lock'), (repo, phase))
        if start.keys() - end.keys():
            locks.setdefault(Path(repo) / 'packed-refs.lock', (repo, phase))
    deadline = time.monotonic() + (1 if online else 0)
    while True:
        blocked = [f'{repo}: {phase} blocked by Git lock {path}'
                   for path, (repo, phase) in locks.items() if os.path.lexists(path)]
        if not blocked:
            return
        remaining = deadline - time.monotonic()
        require(remaining > 0, '\n'.join(blocked))
        time.sleep(min(0.05, remaining))


def transition(manifest, action, *, include_cleanup=False):
    # Check every repository before writing, including on partial retries.
    pending = []
    for path in manifest['skipped']:
        require(not os.path.lexists(path) and not Path(path).parent.is_symlink(),
                f'{path}: skipped repository appeared')
    for repo, record in manifest['repositories'].items():
        require(Path(repo).resolve(strict=True) == Path(repo), f'{repo}: repository path changed')
        live = refs(repo, reject_replacements=action == 'create' or include_cleanup)
        pending.extend(transactions(repo, record, action, live, include_cleanup=include_cleanup))
    check_locks(pending)
    for repo, phase, start, end in pending:
        # Check future cleanup now but only execute it after schema 88 commits.
        if phase != action:
            continue
        commands = ['start']
        for name, sha in start.items():
            op = 'verify' if name in end else 'delete'
            commands.append(f'{op} {name} {sha}')
        for name, sha in end.items() - start.items():
            commands.append(f'create {name} {sha}')
        data = '\n'.join(commands + ['prepare', 'commit', '']).encode()
        try:
            git(repo, 'update-ref', '--no-deref', '--stdin', data=data)
        except ValueError as exc:
            raise ValueError(f'{phase} failed: {exc}') from exc
        print(phase, repo, flush=True)


def evidence(manifest):
    transition(manifest, 'verify', include_cleanup=True)
    candidates = []
    for repo, record in manifest['repositories'].items():
        for c in record['candidates']:
            pin = f"refs/moonhub/mr/{c['mr']}/{c['comparison']}/candidate"
            require(record['old'][pin] == record['new'][f"refs/pull/{c['number']}/merge"]
                    == c['candidate'] and record['repository'] == c['repository'],
                    f'{repo}: candidate ownership changed at {pin}')
            candidates.append(c)
    summary = manifest['summary']
    return dict(site=summary['site'], schema=summary['schema'], frozen=manifest['frozen'],
                candidates=candidates)


def probe_command(timeout):
    return ['node', Path(__file__).resolve().parents[1] / 'deploy/pr-sha-inventory.cjs', str(timeout)]


def upgrade(timeout, preflight=False):
    """Run under the deployment lock, after backup and before restarting writers."""
    require(1 <= timeout <= 2147483, 'invalid migration timeout')
    root = Path(os.environ['MOONHUB_REPO_ROOT']).resolve()
    journal = root / '.pr-sha-88.json'
    probe = probe_command(timeout)
    manifest = None
    with tempfile.TemporaryFile(mode='w+', encoding='utf-8') as stream:
        subprocess.run(probe, stdout=stream, check=True)
        stream.seek(0)
        site = json.loads(stream.readline())
        require(not journal.is_symlink(), 'unexpected symbolic link for PR migration plan')
        if preflight:
            require(not journal.exists(), 'unfinished PR migration: resume offline with upgrade')
            if site and int(site['version']) < 88:
                result = inventory(stream, root, int(site['version']), online=True)
                print(json.dumps(dict(result['summary'], skipped_repositories=result['skipped'])))
            else:
                print('No PR migration required')
            return
        if journal.exists():
            manifest = json.loads(journal.read_text())
            require(site and manifest['site'] == {**site, 'version': '100'},
                    'unfinished PR migration belongs to another database')
            for repo in map(Path, manifest['repositories']):
                require(repo.is_relative_to(root) and repo.resolve(strict=True) == repo,
                        f'PR repository path changed during migration: {repo}')
        if site and int(site['version']) < 88:
            # Versions 84-87 have the same PR inventory columns. Ignore volatile
            # table sizes when checking that a retry still has the same inputs.
            summary = json.loads(stream.readline())
            summary.pop('largest_tables')
            digest = hashlib.sha256(json.dumps(summary, sort_keys=True).encode())
            for line in stream:
                digest.update(line.encode())
            if manifest is None:
                stream.seek(0)
                stream.readline()
                manifest = inventory(stream, root, int(site['version']))
                manifest.update(site={**site, 'version': '100'}, digest=digest.hexdigest())
                # Publish a complete plan on the repository volume before any
                # Git write. A replacement one-off container can resume it.
                with tempfile.NamedTemporaryFile(mode='w', dir=root) as output:
                    json.dump(manifest, output)
                    output.flush()
                    os.fsync(output.fileno())
                    os.link(output.name, journal)
                fd = os.open(root, os.O_DIRECTORY)
                try:
                    os.fsync(fd)
                finally:
                    os.close(fd)
            require(manifest['digest'] == digest.hexdigest(), 'PR inventory changed during migration')
            transition(manifest, 'create', include_cleanup=True)

    # A failed command may have committed. Leave both ref sets and the plan
    # intact. On retry read the schema again before deciding which step to run.
    command = ['moonhub', 'migrate', '--timeout-seconds', str(timeout)]
    if manifest is not None and int(site['version']) < 88:
        with tempfile.NamedTemporaryFile(mode='w') as output:
            json.dump(evidence(manifest), output)
            output.flush()
            subprocess.run([*command, '--pr-ref-evidence', output.name], check=True)
    else:
        subprocess.run(command, check=True)
    if manifest is not None:
        require(json.loads(subprocess.check_output(probe)) == manifest['site'],
                'expected schema 105 in the original database before PR ref cleanup')
        # cleanup validates every repository before changing any of them and
        # accepts a partially completed multi-repository cleanup.
        transition(manifest, 'cleanup')
        transition(manifest, 'verify-clean')
        journal.unlink()


if __name__ == '__main__':
    if sys.argv[1:2] in (['upgrade'], ['preflight']):
        parser = argparse.ArgumentParser(description=upgrade.__doc__)
        parser.add_argument('--timeout-seconds', type=int, default=600)
        upgrade(parser.parse_args(sys.argv[2:]).timeout_seconds, sys.argv[1] == 'preflight')
        sys.exit(0)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=['plan', 'create', 'verify', 'rollback',
                                           'cleanup', 'verify-clean'])
    parser.add_argument('manifest', type=Path)
    parser.add_argument('--root', type=Path)
    parser.add_argument('--evidence', type=Path)
    args = parser.parse_args()
    if args.evidence and args.action != 'verify':
        parser.error('--evidence requires verify')
    if args.action == 'plan':
        if not args.root:
            parser.error('plan requires --root and inventory JSON lines on stdin')
        result = inventory(sys.stdin, args.root.resolve(strict=True))
        with os.fdopen(os.open(args.manifest, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), 'w') as output:
            json.dump(result, output, indent=2)
            output.flush()
            os.fsync(output.fileno())
        print(json.dumps(result['summary']))
    else:
        manifest = json.loads(args.manifest.read_text())
        if args.action in ('rollback', 'create', 'cleanup') and manifest['summary'].get('site'):
            expected = manifest['summary']['site']
            version = 100 if args.action == 'cleanup' else manifest['summary']['schema']
            actual = subprocess.check_output(probe_command(600)).splitlines()[0]
            require(json.loads(actual) == dict(expected, version=str(version)),
                    f'expected original database at schema {version} before {args.action}')
        if args.evidence:
            payload = evidence(manifest)
            with os.fdopen(os.open(args.evidence, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), 'w') as output:
                json.dump(payload, output)
        else:
            transition(manifest, args.action)
