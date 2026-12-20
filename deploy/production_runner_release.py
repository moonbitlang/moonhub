#!/usr/bin/env python3
"""Apply a verified runner AMI release with the existing provider/controller protocol."""
import argparse
from contextlib import contextmanager
import fcntl
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
from urllib.error import HTTPError
from urllib.parse import urlencode, urlsplit
from urllib.request import Request, HTTPSHandler, HTTPRedirectHandler, build_opener

from runner_release import (
    BUCKET, DIGEST, IMAGE, POOL, SHA, aws, canonical, checksum, digest, get_object,
    manifest_path, manifest_pool_set_matches, match,
)


ID = r'[1-9][0-9]*'
NAME = r'[a-zA-Z0-9._-]{1,100}'
ROOT = Path(__file__).resolve().parent
PLATFORMS = {'linux-ci': 'Linux', 'windows-vm': 'Windows'}


@contextmanager
def release_lock(path):
    with path.open('a') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise RuntimeError('Another runner deployment is in progress') from None
        yield


def private_file(path):
    path = Path(path)
    if path.is_symlink() or not path.is_file() or path.stat().st_uid != os.geteuid() or path.stat().st_mode & 0o077:
        raise ValueError(f'Expected an owner-private regular file: {path}')
    return path


def sync_dir(directory):
    fd = os.open(directory, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def save(path, data):
    # The journal must survive an interrupted SSM command independently of the DB.
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as temporary:
        temporary.write(canonical(data))
        temporary.flush()
        os.fsync(temporary.fileno())
    os.replace(temporary.name, path)
    sync_dir(path.parent)


def state(operation, **data):
    with (ROOT / 'production-runner-state.cjs').open() as script:
        output = subprocess.check_output(['docker', 'exec', '-i', '--user', 'git',
            os.environ['MOONHUB_COMPOSE_PROJECT_NAME'] + '-web-1', 'node', '--no-warnings', '-',
            json.dumps(dict(operation=operation, **data))], stdin=script, text=True, timeout=45)
    return json.loads(output)


def poll(label, seconds, fn):
    deadline = time.monotonic() + seconds
    while True:
        result = fn()
        if result:
            return result
        if time.monotonic() >= deadline:
            raise TimeoutError(f'Timed out waiting for {label}')
        time.sleep(5)


def template(pool, version):
    versions = aws('ec2', 'describe-launch-template-versions', '--launch-template-id', pool['template'],
                   '--versions', version)['LaunchTemplateVersions']
    if len(versions) != 1:
        raise RuntimeError(f'Expected one launch template revision for {pool["name"]}')
    return versions[0]['LaunchTemplateData']


def verify_ami(pool, image, revision):
    ami_id = match(IMAGE, image['ami'], 'release AMI')
    records = aws('ec2', 'describe-images', '--owners', 'self', '--image-ids', ami_id)['Images']
    if len(records) != 1:
        raise RuntimeError(f'{ami_id} is not an available AMI in this account')
    actual = records[0]
    tags = {entry['Key']: entry['Value'] for entry in actual['Tags']}
    root = next((entry.get('Ebs', {}) for entry in actual['BlockDeviceMappings']
                 if entry['DeviceName'] == actual['RootDeviceName']), {})
    tagged_revision = match(SHA, tags.get('MoonHubRelease'), 'AMI source SHA')
    tagged_bundle = match(DIGEST, tags.get('MoonHubRuntimeSHA256'), 'AMI runner bundle checksum')
    if (actual['State'] != 'available' or actual['Public'] or actual['Architecture'] != 'x86_64' or
            (actual.get('Platform') == 'windows') != (image['platform'] == 'Windows') or
            tags.get('MoonHubRunnerPool') != pool or
            (revision is not None and (tagged_revision != revision or tagged_bundle != image['bundle_sha256'])) or
            root.get('Encrypted') is not True):
        raise RuntimeError(f'Release AMI {ami_id} has invalid provenance, platform or storage')
    return actual['RootDeviceName'], root['VolumeSize']


def group_ready(pool, version, empty=False):
    groups = aws('autoscaling', 'describe-auto-scaling-groups', '--auto-scaling-group-names',
                 *pool['groups'])['AutoScalingGroups']
    if {group['AutoScalingGroupName'] for group in groups} != set(pool['groups']):
        raise RuntimeError(f'Configured ASGs do not exist for {pool["name"]}')
    for group in groups:
        mixed = group.get('MixedInstancesPolicy', {}).get('LaunchTemplate', {})
        launch = mixed.get('LaunchTemplateSpecification') or group.get('LaunchTemplate', {})
        if launch.get('LaunchTemplateId') != pool['template']:
            raise RuntimeError(f'Unexpected launch template on {group["AutoScalingGroupName"]}')
        if any('LaunchTemplateSpecification' in override for override in mixed.get('Overrides', [])):
            raise RuntimeError(f'Unexpected instance-specific template on {group["AutoScalingGroupName"]}')
        if (version is not None and launch.get('Version') != version) or (empty and (group['DesiredCapacity'] or group['Instances'])):
            return False
    return True


def stage_template(pool, version, ami, revision):
    original = template(pool, version)
    if original['ImageId'] == ami:
        return version
    mappings = original.get('BlockDeviceMappings', [])
    root_device, minimum_size = pool['root']
    root = next((entry.get('Ebs', {}) for entry in mappings if entry['DeviceName'] == root_device), {})
    if (root.get('SnapshotId') or root.get('VolumeSize', minimum_size) < minimum_size or
            root.get('Encrypted') is not True or root.get('DeleteOnTermination') is not True):
        raise RuntimeError(f'Launch template cannot boot the new AMI root for {pool["name"]}')
    expected = dict(original, ImageId=ami)
    description = f'MoonHub {revision} from {version}'
    existing = aws('ec2', 'describe-launch-template-versions', '--launch-template-id', pool['template'],
                   '--filters', f'Name=image-id,Values={ami}')['LaunchTemplateVersions']
    for candidate in existing:
        if candidate.get('VersionDescription') == description:
            if candidate['LaunchTemplateData'] != expected:
                raise RuntimeError(f'Existing release template changed other inputs for {pool["name"]}')
            return match(ID, str(candidate['VersionNumber']), 'staged template version')
    result = aws('ec2', 'create-launch-template-version', request=dict(
        LaunchTemplateId=pool['template'], SourceVersion=version, VersionDescription=description,
        LaunchTemplateData={'ImageId': ami, 'BlockDeviceMappings': mappings},
        ClientToken=digest(canonical([pool['template'], version, ami, revision]))))
    created = result['LaunchTemplateVersion']
    if result.get('Warning') or created['LaunchTemplateData'] != expected:
        raise RuntimeError(f'Created release template changed other inputs for {pool["name"]}')
    return match(ID, str(created['VersionNumber']), 'staged template version')


def same(actual, expected):
    return all(actual[key] == expected[key] for key in ('id', 'name', 'mode', 'revision', 'config'))


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, request, response, code, message, headers, url):
        return None


class Canary:
    def __init__(self, settings):
        origin = urlsplit(os.environ['MOONHUB_SERVER'])
        if origin.scheme != 'https' or not origin.hostname or origin.username or origin.path not in ('', '/') or origin.query or origin.fragment:
            raise ValueError('Canary requires a trusted HTTPS MoonHub origin')
        self.repository = match(NAME + '/' + NAME, settings['repository'], 'canary repository')
        self.url = origin.geturl().rstrip('/') + '/-/api/v1/repos/' + self.repository
        self.token = match('mh_' + DIGEST, private_file(settings['token_file']).read_text().strip(),
                           'MoonHub account token for canary dispatch')
        self.commit = match(SHA, settings['commit'], 'trusted canary commit')
        self.branch = match(NAME, settings['branch'], 'canary branch')
        self.workflow = match(r'\.github/workflows/[a-zA-Z0-9._-]+\.ya?ml', settings['workflow'], 'canary workflow')
        self.opener = build_opener(HTTPSHandler(), NoRedirect())

    def request(self, suffix, body=None):
        request = Request(self.url + suffix, data=None if body is None else canonical(body), headers={
            'Authorization': 'Bearer ' + self.token, 'Content-Type': 'application/json', 'Accept': 'application/json'})
        try:
            with self.opener.open(request, timeout=20) as response:
                return json.load(response)
        except HTTPError as error:
            raise RuntimeError(f'MoonHub canary API returned HTTP {error.code}') from None

    def check_branch(self):
        query = urlencode({'ref': 'refs/heads/' + self.branch, 'path': self.workflow})
        if self.request('/file?' + query)['sha'] != self.commit:
            raise RuntimeError('Canary branch drifted from the reviewed checkout workflow')

    def dispatch(self, target):
        result = self.request('/runs', body={'branch': self.branch, 'workflow': self.workflow, 'jobs': [target['job']],
                                    'runner_group': target['group']})
        number = match(ID, result['number'], 'canary run number')
        if result['commit_sha'] != self.commit:
            self.cancel_many([number])
            raise RuntimeError('Canary branch drifted from the reviewed checkout workflow')
        print(f'{target["name"]}: checkout canary {self.repository} #{number}', flush=True)
        return number

    def cancel(self, number):
        if self.request('/runs/' + number)['run']['status'] != 'completed':
            self.request('/runs/' + number + '/cancel', body={})

    def cancel_many(self, numbers):
        for number in numbers:
            try:
                self.cancel(number)
            except (RuntimeError, ValueError, KeyError, OSError) as error:
                print(f'Could not cancel canary #{number}: {error}', flush=True)

    def verify(self, target, number):
        run = self.request('/runs/' + number)['run']
        if run['status'] != 'completed':
            return None
        if run['conclusion'] != 'success' or run['commit_sha'] != self.commit:
            raise RuntimeError(f'{target["name"]} checkout {self.repository} #{number} concluded {run["conclusion"]} at {run["commit_sha"]}')
        owner, repo = self.repository.split('/')
        actual = state('attempt', owner=owner, repo=repo, number=number, job=target['job'], commit=self.commit)
        if actual['provider'] != target['id'] or actual['actual'] != 'success':
            raise RuntimeError(f'Checkout canary #{number} did not succeed on {target["name"]}')
        if not actual['checked_out']:
            raise RuntimeError(f'Canary #{number} did not complete checkout and HEAD verification on {target["name"]}')
        if 'ami' in target:
            instance = match(r'i-[0-9a-f]{17}', actual['worker'], 'canary EC2 instance')
            records = aws('ec2', 'describe-instances', '--instance-ids', instance)['Reservations']
            if [row['ImageId'] for record in records for row in record['Instances']] != [target['ami']]:
                raise RuntimeError(f'Checkout canary #{number} used the wrong AMI')
        elif (actual['environment'] or {}).get('image') != target['image']:
            raise RuntimeError(f'Checkout canary #{number} used the wrong DinD digest')
        return dict(name=target['name'], provider=actual['provider'], worker=actual['worker'], run=number)


def check_targets(settings, pools, dind):
    owner, repo = match(NAME + '/' + NAME, settings['canary']['repository'], 'canary repository').split('/')
    state('release-targets', owner=owner, repo=repo, providers=list(pools.values()), targets=[*pools.values(), *dind])


def configure_targets(settings, manifest):
    pools = settings['pools']
    if not manifest_pool_set_matches(manifest, pools):
        raise ValueError('Runner manifest must account for every configured production pool')
    ids = set()
    groups = set()
    for key, pool in pools.items():
        match(POOL, key, 'pool key')
        match(NAME, pool['name'], 'provider name')
        match(ID, pool['id'], 'provider ID')
        match(r'lt-[0-9a-f]{17}', pool['template'], 'launch template ID')
        if pool['id'] in ids or not pool['groups'] or groups.intersection(pool['groups']):
            raise ValueError('Each release pool needs its own provider and ASGs')
        ids.add(pool['id'])
        groups.update(match(NAME, group, 'ASG name') for group in pool['groups'])
    return {key: dict(pool, ami=match(IMAGE, manifest['pools'][key]['ami'], 'release AMI'))
            if key in manifest['pools'] else dict(pool) for key, pool in pools.items()}


def dind_targets(settings, revision, journal_path=None):
    source = Path(journal_path) if journal_path else Path(settings['dind_journal'])
    journal = json.loads(private_file(source).read_bytes())
    if 'variants' in journal:
        if journal.get('source_sha') != revision:
            raise RuntimeError('Prepared DinD images do not match the runner release SHA')
        policy = json.loads(private_file(os.environ['MOONHUB_DIND_ENVIRONMENTS_FILE']).read_bytes())
        current = json.loads(private_file(settings['dind_journal']).read_bytes())
        if (not policy.get('environments') or {row['name'] for row in policy['environments']} != set(settings['dind']) or
                policy.get('provider', {}).get('id') != current['after']['id']):
            raise RuntimeError('Every release-managed DinD environment needs a canary')
        managed = set(current['managed'])
        environments = {row['name']: row for row in current['after']['environments']}
        declarations = {row['name']: row for row in policy['environments']}
        variants = {row['selector']: row['image'] for row in journal['variants']}
        default_managed = False
        targets = []
        for name, declaration in declarations.items():
            environment = environments.get(name)
            if not environment or environment['id'] not in managed:
                raise RuntimeError(f'DinD environment {name} is not release-managed')
            if (declaration.get('selector') != environment['environment']['selector'] or
                    declaration.get('architecture') != environment['environment']['architecture']):
                raise RuntimeError(f'DinD release policy differs from the current {name} environment')
            selector = declaration['selector']
            if selector not in variants:
                raise RuntimeError(f'Missing prepared DinD image for {name}')
            default_managed = default_managed or bool(environment['is_default'])
            target = settings['dind'][name]
            targets.append(dict(target, name=name, id=policy['provider']['id'], image=variants[selector]))
        if not default_managed:
            raise RuntimeError('The production DinD default must belong to the release image policy')
        return targets
    release = journal.get('release', journal)
    if release['source_sha'] != revision:
        raise RuntimeError('DinD is still using a different release')
    after = journal.get('after')
    managed_ids = journal.get('managed', [])
    if after is None or not managed_ids:
        raise RuntimeError('Prepared DinD release manifest has no managed environment bindings')
    managed = {row['name']: row for row in after['environments'] if row['id'] in managed_ids}
    if not any(row['is_default'] for row in managed.values()):
        raise RuntimeError('The production DinD default must belong to the release image policy')
    if set(managed) != set(settings['dind']):
        raise RuntimeError('Every release-managed DinD environment needs one canary')
    return [dict(target, name=name, id=after['id'], image=managed[name]['environment']['image'])
            for name, target in settings['dind'].items()]


def drain(pools, current):
    def empty():
        rows = state('state', providers=current)
        for row, expected in zip(rows, current):
            if not same(row, expected) or row['paused'] != 1:
                raise RuntimeError(f'Unexpected configuration while draining {row["name"]}')
        # An unacknowledged controller may already have switched one of its
        # ASGs. Drain every group regardless of its current template version.
        return all(not row['active'] for row in rows) and all(
            group_ready(pools[row['name']], None, empty=True) for row in rows)
    poll('paused runner jobs and instances to drain', 10 * 60, empty)


def await_applied(entries, pools, paused):
    def ready():
        rows = state('state', providers=entries)
        for row, expected in zip(rows, entries):
            if not same(row, expected) or row['paused'] != paused:
                raise RuntimeError(f'Unexpected configuration during controller acknowledgement: {row["name"]}')
        return all(row['applied'] for row in rows) and all(
            group_ready(pools[row['name']], row['config']['template_version']) for row in rows)
    poll('runner controllers to apply the pinned launch template versions', 3 * 60, ready)


def restore(saved, pools, journal):
    before, after = saved['before'], saved['after']
    rows = state('state', providers=before)
    for row, original, target in zip(rows, before, after):
        reverted = dict(original, revision=str(int(target['revision']) + 1))
        if not any(same(row, item) for item in (original, target, reverted)):
            raise RuntimeError(f'Rollback conflict on {row["name"]}; inspect {journal}')
    if all(same(row, original) and not row['paused'] for row, original in zip(rows, before)):
        # Preflight can fail before the rollover owns any pause or binding.
        # Leave live capacity and running jobs alone in that case.
        return
    state('pause', providers=rows)
    rows = state('state', providers=before)
    drain(pools, rows)
    changes = [dict(row, changes=original['config']) for row, original, target in zip(rows, before, after)
               if same(row, target) and not same(row, original)]
    state('change', providers=changes)
    expected = state('state', providers=before)
    for row, original, target in zip(expected, before, after):
        reverted = dict(original, revision=str(int(target['revision']) + 1))
        if not any(same(row, item) for item in (original, reverted)):
            raise RuntimeError(f'Rollback settings do not match the journal: {journal}')
    await_applied(expected, pools, paused=1)
    state('resume', providers=expected)


def verified_receipts(directory, revision, manifest_sha, policy_sha):
    # The SHA-only receipt was written by the previous rollout implementation.
    receipt = directory / f'{revision}-{manifest_sha}-{policy_sha}.json'
    legacy = directory / f'{revision}.json'
    paths = [receipt] if receipt.exists() else []
    if legacy.exists():
        saved = json.loads(private_file(legacy).read_bytes())
        if saved['manifest'] == manifest_sha and saved['deployment_policy'] == policy_sha:
            paths.append(legacy)
    return paths


def recover(settings, manifest, manifest_sha, directory):
    journal = directory / 'pending.json'
    policy_sha = digest(canonical(settings))
    receipts = verified_receipts(directory, manifest['revision'], manifest_sha, policy_sha)
    if journal.exists():
        saved = json.loads(private_file(journal).read_bytes())
    elif receipts:
        saved = json.loads(private_file(receipts[0]).read_bytes())
    else:
        return
    if saved['manifest'] != manifest_sha or saved['deployment_policy'] != policy_sha:
        raise RuntimeError(f'Runner release policy or manifest conflicts with {journal}')
    pools = configure_targets(settings, manifest)
    saved['rollback'] = True
    save(journal, saved)
    if saved['runs']:
        try:
            Canary(settings['canary']).cancel_many(saved['runs'])
        except (OSError, ValueError) as error:
            print(f'Could not initialize canary cancellation: {error}', file=sys.stderr, flush=True)
    restore(saved, {pool['name']: pool for pool in pools.values()}, journal)
    for receipt in receipts:
        receipt.unlink()
    sync_dir(directory)
    journal.unlink()
    sync_dir(directory)


def prepare(settings, manifest, manifest_sha, directory, dind_manifest_path):
    pools = configure_targets(settings, manifest)
    policy_sha = digest(canonical(settings))
    pending_path = directory / 'pending.json'
    if not dind_manifest_path:
        raise ValueError('Prepared DinD manifest is required for runner canary preparation')
    dind_manifest_path = private_file(dind_manifest_path)
    dind_data = dind_manifest_path.read_bytes()
    dind_manifest_sha = digest(dind_data)
    dind_manifest = json.loads(dind_data)
    if dind_manifest.get('source_sha') != manifest['revision']:
        raise RuntimeError('Prepared DinD images do not match the runner release SHA')
    if pending_path.exists():
        pending = json.loads(private_file(pending_path).read_bytes())
        if pending['manifest'] != manifest_sha or pending['deployment_policy'] != policy_sha:
            raise RuntimeError(f'Runner release policy or manifest conflicts with {pending_path}')
        if not pending.get('rollback') and pending.get('dind_manifest_sha') == dind_manifest_sha:
            return
        recover(settings, manifest, manifest_sha, directory)
    else:
        receipts = verified_receipts(directory, manifest['revision'], manifest_sha, policy_sha)
        if receipts:
            saved = json.loads(private_file(receipts[0]).read_bytes())
            if saved.get('dind_manifest_sha') == dind_manifest_sha:
                return
            recover(settings, manifest, manifest_sha, directory)
    canary = Canary(settings['canary'])
    canary.check_branch()
    canary.request('/runs')
    policy = json.loads(private_file(os.environ['MOONHUB_DIND_ENVIRONMENTS_FILE']).read_bytes())
    if not policy['environments'] or {item['name'] for item in policy['environments']} != set(settings['dind']):
        raise RuntimeError('Configure a canary for every release-managed DinD environment')
    dind_id = match(ID, policy['provider']['id'], 'DinD provider ID')
    for target in [*pools.values(), *settings['dind'].values()]:
        match(NAME, target['job'], 'canary job')
        match(r'[a-zA-Z0-9._-]{1,64}', target['group'], 'canary runner group')
    check_targets(settings, pools, [dict(target, id=dind_id) for target in settings['dind'].values()])
    before = state('state', providers=list(pools.values()))
    after = []
    images = dict(manifest['pools'])
    for row, (key, pool) in zip(before, pools.items()):
        platform = PLATFORMS.get(row['config'].get('execution_mode'))
        image = manifest['pools'].get(key)
        if (row['name'] != pool['name'] or row['paused'] or row['mode'] != 'asg' or not row['applied'] or
                platform is None or (image is not None and platform != image['platform'])):
            raise RuntimeError(f'{pool["name"]} must be the active, applied ASG provider in the release policy')
        version = match(ID, row['config']['template_version'], 'applied template version')
        if not group_ready(pool, version):
            raise RuntimeError(f'Current ASG binding differs from MoonHub for {row["name"]}')
        if image is None:
            ami = match(IMAGE, template(pool, version)['ImageId'], 'currently applied runner AMI')
            images[key] = dict(ami=ami, platform=platform)
            verify_ami(key, images[key], None)
            after.append(row)
            continue
        root = verify_ami(key, image, manifest['revision'])
        config = dict(row['config'], template_version=stage_template(dict(pool, root=root), version, pool['ami'], manifest['revision']))
        if platform == 'Linux':
            config['runner_image'] = 'moonhub-linux-ci:release-' + manifest['revision']
        after.append(dict(row, config=config, revision=str(int(row['revision']) + int(config != row['config']))))
    journal = dict(revision=manifest['revision'], manifest=manifest_sha, deployment_policy=digest(canonical(settings)),
         dind_manifest=str(Path(dind_manifest_path).resolve()), dind_manifest_sha=dind_manifest_sha,
         pools=images, before=before, after=after, runs=[])
    save(pending_path, journal)


def rollout(settings, manifest, manifest_sha, directory, dind_manifest_path=None):
    pools = configure_targets(settings, manifest)
    by_name = {pool['name']: pool for pool in pools.values()}
    journal = directory / 'pending.json'
    policy_sha = digest(canonical(settings))
    receipt = directory / f'{manifest["revision"]}-{manifest_sha}-{policy_sha}.json'
    path = journal
    if not journal.exists():
        receipts = verified_receipts(directory, manifest['revision'], manifest_sha, policy_sha)
        if receipts:
            path = receipts[0]
    saved = json.loads(private_file(path).read_bytes())
    if saved['manifest'] != manifest_sha or saved['deployment_policy'] != policy_sha:
        raise RuntimeError(f'Runner release policy or manifest conflicts with {path}')
    if saved.get('rollback'):
        raise RuntimeError(f'Runner rollback remains pending: {path}')
    before, after = saved['before'], saved['after']
    images = dict(manifest['pools'])
    for key in manifest.get('retained_pools', []):
        images[key] = saved['pools'][key]
        pools[key]['ami'] = match(IMAGE, images[key]['ami'], 'journaled retained runner AMI')
    dind_manifest_path = dind_manifest_path or saved.get('dind_manifest')
    if path != journal:
        if dind_manifest_path and saved.get('dind_manifest_sha') != checksum(private_file(dind_manifest_path)):
            raise RuntimeError('Prepared DinD manifest changed since checkout verification. Retry the release to prepare it again.')
        for key, image in images.items():
            verify_ami(key, image, manifest['revision'] if key in manifest['pools'] else None)
        await_applied(after, by_name, paused=0)
        dind = dind_targets(settings, manifest['revision'], dind_manifest_path)
        check_targets(settings, pools, dind)
        if {target['name']: target['image'] for target in dind} != saved['dind_images']:
            raise RuntimeError('DinD images changed after the checkout canaries')
        print(f'Runner release already verified: {path}', flush=True)
        return

    # A prior invocation may have stopped after switching the DB or dispatching
    # canaries. Only resume known states and cancel stale canaries before retrying.
    rows = state('state', providers=before)
    changes = []
    for row, original, target in zip(rows, before, after):
        if same(row, target):
            continue
        if not same(row, original):
            raise RuntimeError(f'Runner configuration drifted since release preparation: {row["name"]}')
        changes.append(dict(row, paused=1, changes=target['config']))
    try:
        if not dind_manifest_path or saved.get('dind_manifest_sha') != checksum(private_file(dind_manifest_path)):
            raise RuntimeError('Prepared DinD manifest changed since runner release preparation')
        canary = Canary(settings['canary'])
        canary.cancel_many(saved['runs'])
        saved['runs'] = []
        save(journal, saved)
        for key, image in images.items():
            verify_ami(key, image, manifest['revision'] if key in manifest['pools'] else None)
        dind = dind_targets(settings, manifest['revision'], dind_manifest_path)
        canary.check_branch()
        check_targets(settings, pools, dind)
        state('pause', providers=rows)
        drain(by_name, rows)
        state('change', providers=changes)
        await_applied(after, by_name, paused=1)
        state('resume', providers=[dict(row, paused=1) for row in after])
        pending = {}
        for target in [*pools.values(), *dind]:
            number = canary.dispatch(target)
            pending[number] = target
            saved['runs'].append(number)
            save(journal, saved)

        verified = []

        def verify_pending():
            for number, target in list(pending.items()):
                result = canary.verify(target, number)
                if result is not None:
                    verified.append(result)
                    del pending[number]
            return not pending

        poll('checkout canaries for the release pools and DinD environments', 20 * 60, verify_pending)
        saved['verified'] = verified
        saved['dind_images'] = {target['name']: target['image'] for target in dind}
        if dind_manifest_path:
            saved['dind_manifest'] = str(Path(dind_manifest_path).resolve())
        await_applied(after, by_name, paused=0)
        check_targets(settings, pools, dind)
    except Exception as error:
        print(f'Runner checkout rollout failed: {error}', file=sys.stderr, flush=True)
        try:
            recover(settings, manifest, manifest_sha, directory)
        except Exception as recovery_error:
            raise RuntimeError(f'{error}; runner recovery requires attention: {recovery_error}; journal: {journal}') from error
        raise
    save(journal, saved)
    os.replace(journal, receipt)
    sync_dir(directory)
    print(f'Verified release runners: {receipt}', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('operation', choices=['prepare', 'apply', 'recover'])
    parser.add_argument('revision')
    parser.add_argument('manifest_sha')
    parser.add_argument('--dind-manifest')
    args = parser.parse_args()
    revision = match(SHA, args.revision, 'release SHA')
    manifest_sha = match(DIGEST, args.manifest_sha, 'runner manifest checksum')
    settings = json.loads(private_file(os.environ['MOONHUB_RUNNER_RELEASE_FILE']).read_bytes())
    bucket = match(BUCKET, settings['bucket'], 'runner release bucket')
    directory = Path(os.environ.get('MOONHUB_RUNNER_RELEASE_STATE', '/var/lib/moonhub-runner/releases'))
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    if directory.is_symlink() or directory.stat().st_uid != os.geteuid() or directory.stat().st_mode & 0o077:
        raise ValueError(f'Expected an owner-private release state directory: {directory}')
    project = match(r'[a-z0-9][a-z0-9_-]*', os.environ['MOONHUB_COMPOSE_PROJECT_NAME'], 'Compose project')
    lock = Path(os.environ.get('MOONHUB_PRODUCTION_LOCK_DIR', f'/run/lock/{project}-production.lock'))
    with tempfile.TemporaryDirectory() as stage:
        with release_lock(lock):
            path = Path(stage) / 'manifest.json'
            get_object(bucket, manifest_path(revision, manifest_sha), path)
            if checksum(path) != manifest_sha:
                raise ValueError('Fetched runner release manifest does not match the approved checksum')
            manifest = json.loads(path.read_bytes())
            if manifest['revision'] != revision or not manifest_pool_set_matches(manifest, settings['pools']):
                raise ValueError('Runner release manifest does not belong to this deployment')
            operation = {'prepare': prepare, 'apply': rollout, 'recover': recover}[args.operation]
            if args.operation in ('prepare', 'apply'):
                operation(settings, manifest, manifest_sha, directory, args.dind_manifest)
            else:
                operation(settings, manifest, manifest_sha, directory)


if __name__ == '__main__':
    try:
        main()
    except (RuntimeError, KeyError, ValueError, OSError, subprocess.SubprocessError) as error:
        raise SystemExit(str(error))
