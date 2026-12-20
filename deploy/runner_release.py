#!/usr/bin/env python3
"""Build and cold-test private, immutable runner AMIs from the approved CI artifacts."""
import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timezone


SHA = r'[0-9a-f]{40}'
DIGEST = r'[0-9a-f]{64}'
POOL = r'[a-z][a-z0-9-]{0,31}'
BUCKET = r'[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]'
IMAGE = r'ami-[0-9a-f]{17}'
ROOT = Path(__file__).resolve().parent
MANAGED_TAG = 'MoonHubRunnerManaged'


def match(pattern, value, label):
    if not isinstance(value, str) or not re.fullmatch(pattern, value):
        raise ValueError(f'Invalid {label}')
    return value


def canonical(value):
    return (json.dumps(value, sort_keys=True, separators=(',', ':')) + '\n').encode()


def digest(data):
    return hashlib.sha256(data).hexdigest()


def checksum(path):
    hasher = hashlib.sha256()
    with path.open('rb') as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b''):
            hasher.update(chunk)
    return hasher.hexdigest()


def aws(*args, request=None, missing=()):
    cmd = [os.environ.get('MOONHUB_AWS_CLI', 'aws'), *args, '--no-cli-pager', '--output', 'json']
    if request is not None:
        cmd += ['--cli-input-json', json.dumps(request)]
    result = subprocess.run(cmd, capture_output=True, text=True, timeout=120)
    if result.returncode:
        if any(f'({error})' in result.stderr for error in missing):
            return None
        raise RuntimeError(f'AWS {args[0]} {args[1]} failed: {result.stderr.strip()}')
    return json.loads(result.stdout) if result.stdout.strip() else {}


def object_path(revision, name):
    return f'moonhub-runner-releases/{revision}/{name}'


def manifest_path(revision, manifest_sha):
    return object_path(revision, f'{manifest_sha}.json')


def get_object(bucket, key, path):
    aws('s3api', 'get-object', '--bucket', bucket, '--key', key, str(path))


def put_object(bucket, key, path, expected):
    encoded = base64.b64encode(bytes.fromhex(expected)).decode()
    uploaded = aws('s3api', 'put-object', '--bucket', bucket, '--key', key, '--body', str(path),
                   '--if-none-match', '*', '--server-side-encryption', 'AES256', '--checksum-algorithm', 'SHA256',
                   '--checksum-sha256', encoded, missing=('PreconditionFailed', 'ConditionalRequestConflict'))
    if uploaded is None:
        saved = aws('s3api', 'head-object', '--bucket', bucket, '--key', key, '--checksum-mode', 'ENABLED')
        if saved.get('ChecksumSHA256') != encoded:
            raise RuntimeError(f'An existing release object differs: {key}')


def build_policy(raw, account, region):
    bucket = match(BUCKET, raw['bucket'], 'release bucket')
    pools = raw['pools']
    if not isinstance(pools, dict) or not (2 <= len(pools) <= 12):
        raise ValueError('Configure the release-managed Linux and Windows pools')
    for name, pool in pools.items():
        match(POOL, name, 'pool key')
        match(IMAGE, pool['base_ami'], 'base AMI')
        match(rf'arn:aws:imagebuilder:{region}:{account}:infrastructure-configuration/[a-z0-9_-]+',
              pool['infrastructure'], 'Image Builder infrastructure in this account and region')
        if type(pool['disk_gib']) is not int or not 1 <= pool['disk_gib'] <= 16384:
            raise ValueError(f'Invalid root volume size for {name}')
        if pool['platform'] == 'Linux':
            if pool['selector'] not in ('ubuntu-22.04', 'ubuntu-24.04'):
                raise ValueError(f'Unsupported Linux runtime for {name}')
            task_image = match(
                r'[a-z0-9./_-]+(?::[a-zA-Z0-9._-]+|@sha256:' + DIGEST + r')',
                pool['base_task_image'], 'preloaded Linux task image',
            )
            expected_registry = f'{account}.dkr.ecr.{region}.amazonaws.com/'
            if not task_image.startswith(expected_registry):
                raise ValueError(f'Linux task image for {name} must use this account\'s regional ECR repository')
            match(r'sha256:' + DIGEST, pool['base_task_id'], 'preloaded Linux image ID')
            match(r'/dev/(sd|xvd)[a-z][0-9]?', pool['root_device'], 'Linux AMI root device')
        elif pool['platform'] != 'Windows':
            raise ValueError(f'Unsupported Image Builder platform for {name}')
    if {pool['platform'] for pool in pools.values()} != {'Linux', 'Windows'}:
        raise ValueError('The runner release needs both Linux and Windows pools')
    return bucket, pools


def manifest_pool_set_matches(manifest, configured):
    pools = manifest.get('pools')
    if not isinstance(pools, dict):
        return False
    if manifest.get('format') == 1:
        return 'retained_pools' not in manifest and set(pools) == set(configured)
    retained = manifest.get('retained_pools')
    return (manifest.get('format') == 2 and bool(pools) and isinstance(retained, list) and
            all(isinstance(name, str) for name in retained) and len(set(retained)) == len(retained) and
            set(pools).isdisjoint(retained) and set(pools).union(retained) == set(configured))


def component(pool, revision, bundle_uri, bundle_sha, region):
    linux = pool['platform'] == 'Linux'
    image = f'moonhub-linux-ci:release-{revision}'
    if linux:
        archive = '/var/tmp/moonhub-release-runtime.tar'
        verify = f"printf '%s  %s\\n' {bundle_sha} {archive} | sha256sum --check --strict"
        bake = base64.b64encode((ROOT / 'runner-release-linux.sh').read_bytes()).decode()
        # AWSTOE reserves double braces for parameter interpolation. Decode
        # the tracked shell script at runtime so its Dockerfile templates stay
        # literal until Docker builds the image.
        install = f"printf '%s' {shlex.quote(bake)} | base64 -d | bash -s -- {shlex.join([archive, pool['base_task_image'], image, revision])}"
        registry = pool['base_task_image'].split('/', 1)[0]
        authenticate_and_pull = '\n'.join([
            'docker_config=$(mktemp -d)',
            "trap 'rm -rf -- \"$docker_config\"' EXIT",
            'export DOCKER_CONFIG=$docker_config',
            f"aws ecr get-login-password --region {shlex.quote(region)} | "
            f"docker login --username AWS --password-stdin {shlex.quote(registry)}",
            f'docker pull {shlex.quote(pool["base_task_image"])}',
            f'docker logout {shlex.quote(registry)}',
        ])
        base_ref = shlex.quote(pool['base_task_image'])
        expected_id = shlex.quote(pool['base_task_id'])
        check_id = (
            f'actual_id=$(docker inspect --type image --format "$(printf \'%b\' \'\\173\\173.Id\\175\\175\')" {base_ref})\n'
            f'if [ "$actual_id" != {expected_id} ]; then\n'
            f'  printf "Base task image %s ID mismatch. Expected %s, got %s.\\n" {base_ref} {expected_id} "$actual_id" >&2\n'
            '  exit 1\n'
            'fi'
        )
        commands = ['set -Eeuo pipefail', verify, authenticate_and_pull, check_id,
                    install, f'rm -- {archive}', 'cloud-init clean --logs --machine-id']
        test = ['set -Eeuo pipefail', '/usr/local/bin/moonhub-runner --help >/dev/null',
                'printf "%s\\n" "Starting the Linux CI task container and its Docker daemon."',
                'timeout --kill-after=5s 55s docker run --rm --network none --privileged '
                '--cgroupns private --pids-limit 512 --memory 4096m --cpus 2 '
                '--tmpfs /tmp:rw,exec,nosuid,nodev,size=1g --volume /workspace '
                f'--volume /var/lib/docker {image} --linux-ci --probe-environment | '
                """python3 -c 'import json,sys; probe=json.load(sys.stdin); sys.exit(0 if probe["assignment_version"] == 20 and set("scripts actions checkout moonbit oidc api dependencies secrets reports containers".split()).issubset(probe["capabilities"]) else 1)'""",
                f'docker run --rm --network none --user 10001:10001 --entrypoint bash {image} '
                "-e -o pipefail -c 'test \"$(printf 4d6f6f6e487562 | xxd -r -p)\" = MoonHub'",
                f'docker run --rm --network none --entrypoint node {image} --check /usr/local/lib/moonhub/actions/runtime.mjs']
    else:
        archive = r'C:\Windows\Temp\moonhub-release-runtime.zip'
        commands = [
            "$ErrorActionPreference = 'Stop'",
            f"if ((Get-FileHash '{archive}' -Algorithm SHA256).Hash.ToLowerInvariant() -ne '{bundle_sha}') {{ throw 'Release bundle checksum mismatch' }}",
            "$ProgressPreference = 'SilentlyContinue'",
            "$awsCommand = Get-Command aws.exe -ErrorAction SilentlyContinue",
            "$awsCliReady = $false",
            "if ($awsCommand) {",
            "  $awsVersion = (& $awsCommand.Source --version 2>&1 | Out-String).Trim()",
            "  $awsCliReady = ($LASTEXITCODE -eq 0 -and $awsVersion -match '^aws-cli/2\\.38\\.6(?:\\s|$)')",
            "}",
            "if (!$awsCliReady) {",
            "$awsCliMsi = Join-Path $env:SystemRoot 'Temp\\moonhub-aws-cli.msi'",
            "$awsCliLog = [IO.Path]::ChangeExtension($awsCliMsi, '.log')",
            "try {",
            "  Invoke-WebRequest 'https://awscli.amazonaws.com/AWSCLIV2-2.38.6.msi' -OutFile $awsCliMsi -UseBasicParsing -TimeoutSec 300",
            "  if ((Get-FileHash $awsCliMsi -Algorithm SHA256).Hash.ToLowerInvariant() -ne 'd954d0a917b486e0d68c357ab6caa24a930573f12849b5f6770347b7a7db1353') { throw 'AWS CLI MSI checksum mismatch' }",
            "  $args = '/i \"{0}\" /qn /norestart /l*v \"{1}\"' -f $awsCliMsi, $awsCliLog",
            "  $installer = Start-Process msiexec.exe -ArgumentList $args -Wait -PassThru",
            "  if ($installer.ExitCode -notin 0,3010) {",
            "    if (Test-Path $awsCliLog) { Get-Content $awsCliLog -Tail 40 }",
            "    throw \"AWS CLI MSI installation failed ($($installer.ExitCode))\"",
            "  }",
            "} finally { Remove-Item $awsCliMsi, $awsCliLog -Force -ErrorAction SilentlyContinue }",
            "}",
            "$env:Path += ';' + [Environment]::GetEnvironmentVariable('Path', 'Machine')",
            "$stage = 'C:/moonhub-build'",
            'New-Item -ItemType Directory $stage | Out-Null',
            f"try {{ & tar.exe -xf '{archive}' -C $stage; if ($LASTEXITCODE -ne 0) {{ throw 'Cannot unpack release bundle' }}; & \"$stage/windows-runner/install-vm-image.ps1\" }} finally {{ Remove-Item $stage -Recurse -Force; Remove-Item '{archive}' -Force }}",
        ]
        # Image Builder generalizes Windows and verifies the image on a fresh
        # instance. Keep SSM installed for MoonHub's normal bootstrap path.
        test = ["$ErrorActionPreference = 'Stop'", "& aws.exe --version",
                "if ($LASTEXITCODE -ne 0) { throw 'AWS CLI failed cold boot' }",
                "& 'C:/moonhub/pwsh/pwsh.exe' -NoProfile -NonInteractive -File 'C:/moonhub/ci-host.ps1' -ProbeJobTools",
                "if ($LASTEXITCODE -ne 0) { throw 'Windows job tools failed cold boot' }",
                "$probe = & 'C:/moonhub/bin/moonhub-runner.exe' execute --probe-environment | ConvertFrom-Json",
                "if ($probe.assignment_version -ne 20) { throw 'Windows runner requires assignment version 20' }",
                "foreach ($name in 'scripts','actions','checkout','moonbit','oidc','api','dependencies','secrets','reports') { if ($probe.capabilities -notcontains $name) { throw 'Windows runner lacks a required capability' } }",
                "if ($LASTEXITCODE -ne 0) { throw 'Windows runner failed cold boot' }",
                "& 'C:/moonhub/bin/node.exe' --check 'C:/moonhub/actions/runtime.mjs'",
                "if ($LASTEXITCODE -ne 0) { throw 'Windows Actions runtime failed cold boot' }"]
    def execute(name, lines):
        return dict(name=name, action='ExecuteBash' if linux else 'ExecutePowerShell', inputs={'commands': lines})
    return dict(schemaVersion='1.0', phases=[
        dict(name='build', steps=[dict(name='DownloadRuntime', action='S3Download',
                                      inputs=[dict(source=bundle_uri, destination=archive)]),
                                  execute('InstallRuntime', commands)]),
        dict(name='test', steps=[execute('VerifyColdBoot', test)]),
    ])


def prepare_image(name, pool, revision, account, region, bundle_uri, bundle_sha, attempt, *, wait=time.sleep):
    data = component(pool, revision, bundle_uri, bundle_sha, region)
    instance_config = {}
    if pool['platform'] == 'Linux':
        instance_config['additionalInstanceConfiguration'] = {'systemsManagerAgent': {'uninstallAfterBuild': False}}
    fingerprint = digest(canonical([name, pool, data, instance_config]))
    resource = f'moonhub-{name}-{fingerprint[:20]}'
    tags = {'MoonHubRelease': revision, 'MoonHubRunnerPool': name, 'MoonHubRuntimeSHA256': bundle_sha,
            MANAGED_TAG: 'true', 'MoonHubImageBuilderResource': resource}
    component_arn = f'arn:aws:imagebuilder:{region}:{account}:component/{resource}/1.0.0/1'
    recipe_arn = f'arn:aws:imagebuilder:{region}:{account}:image-recipe/{resource}/1.0.0'
    versions_arn = f'arn:aws:imagebuilder:{region}:{account}:image/{resource}/1.0.0'
    aws('imagebuilder', 'create-component', request=dict(name=resource, semanticVersion='1.0.0',
        data=canonical(data).decode(), platform=pool['platform'], tags=tags,
        clientToken=digest(canonical(['component', fingerprint]))),
        missing=('ResourceAlreadyExistsException',))
    aws('imagebuilder', 'create-image-recipe', request=dict(name=resource, semanticVersion='1.0.0',
        parentImage=pool['base_ami'], components=[{'componentArn': component_arn}], tags=tags, amiTags=tags,
        blockDeviceMappings=[{'deviceName': '/dev/sda1' if pool['platform'] == 'Windows' else pool['root_device'],
                              'ebs': {'encrypted': True, 'deleteOnTermination': True, 'volumeType': 'gp3',
                                      'volumeSize': pool['disk_gib']}}],
        clientToken=digest(canonical(['recipe', fingerprint])), **instance_config),
        missing=('ResourceAlreadyExistsException',))
    existing = aws('imagebuilder', 'list-image-build-versions', '--image-version-arn', versions_arn,
                   missing=('ResourceNotFoundException',)) or {}
    active = [image for image in existing.get('imageSummaryList', [])
              if image['state']['status'] not in ('FAILED', 'CANCELLED', 'DELETED', 'DEPRECATED', 'DISABLED')]
    if len(active) > 1:
        raise RuntimeError(f'Multiple reusable Image Builder builds for {name}')
    started = time.monotonic()
    image_arn = active[0]['arn'] if active else aws('imagebuilder', 'create-image', request=dict(
        imageRecipeArn=recipe_arn, infrastructureConfigurationArn=pool['infrastructure'],
        imageTestsConfiguration={'imageTestsEnabled': True}, tags=tags,
        clientToken=digest(canonical([fingerprint, attempt]))))['imageBuildVersionArn']
    print(f'{name}: {image_arn}', flush=True)
    deadline = time.monotonic() + 90 * 60
    previous_state = None
    while time.monotonic() < deadline:
        result = aws('imagebuilder', 'get-image', '--image-build-version-arn', image_arn)['image']
        state = result['state']['status']
        if state != previous_state:
            created = result.get('dateCreated')
            if created:
                elapsed = int((datetime.now(timezone.utc) -
                               datetime.fromisoformat(created.replace('Z', '+00:00'))).total_seconds())
            else:
                elapsed = int(time.monotonic() - started)
            print(f'{name}: Image Builder state {state} after {elapsed // 60}m {elapsed % 60}s', flush=True)
            previous_state = state
        if state == 'AVAILABLE':
            available = [item['image'] for item in result['outputResources']['amis']
                         if item['region'] == region and item['accountId'] == account]
            if len(available) != 1:
                raise RuntimeError(f'Expected one private AMI for {name} in {region}')
            return dict(ami=match(IMAGE, available[0], 'built AMI'), base_ami=pool['base_ami'],
                        platform=pool['platform'], bundle_sha256=bundle_sha, image_build=image_arn)
        if state in ('FAILED', 'CANCELLED', 'DELETED', 'DEPRECATED', 'DISABLED'):
            raise RuntimeError(f'{name} image build {state}: {result["state"].get("reason", "")}. Inspect {image_arn}.')
        wait(30)
    raise TimeoutError(f'{name} Image Builder still running: {image_arn}; release retry can resume it')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('mode', choices=['find', 'build'])
    parser.add_argument('--windows', type=Path)
    parser.add_argument('--linux', type=Path)
    parser.add_argument('--checksum')
    parser.add_argument('--platforms', choices=['linux', 'windows', 'linux,windows'], default='linux,windows')
    args = parser.parse_args()
    platforms = args.platforms.split(',')
    if args.mode == 'build':
        if 'windows' in platforms and (args.windows is None or args.checksum is None):
            parser.error('building Windows needs --windows and --checksum')
        if 'linux' in platforms and args.linux is None:
            parser.error('building Linux needs --linux')
    revision = match(SHA, os.environ['GITHUB_SHA'], 'release SHA')
    region = match(r'[a-z]{2}-[a-z]+-[1-9]', os.environ['AWS_REGION'], 'AWS region')
    account = match(r'[0-9]{12}', aws('sts', 'get-caller-identity')['Account'], 'AWS account')
    policy = json.loads(os.environ['RUNNER_RELEASE_POLICY'])
    bucket, pools = build_policy(policy, account, region)
    prefix = object_path(revision, '')
    policy_sha = digest(canonical(policy))
    build_pools = {name: pool for name, pool in pools.items() if pool['platform'].lower() in platforms}
    retained_pools = sorted(pools.keys() - build_pools.keys())

    def matches_candidate(manifest):
        return (manifest.get('revision') == revision and manifest.get('policy_sha256') == policy_sha and
                manifest_pool_set_matches(manifest, pools) and set(manifest['pools']) == set(build_pools))

    objects = aws('s3api', 'list-objects-v2', '--bucket', bucket, '--prefix', prefix)
    saved_manifests = [item['Key'] for item in objects.get('Contents', [])
                       if re.fullmatch(re.escape(prefix) + DIGEST + r'\.json', item['Key'])]
    with tempfile.TemporaryDirectory() as stage:
        path = Path(stage) / 'manifest.json'
        saved = False
        for key in saved_manifests:
            get_object(bucket, key, path)
            manifest = json.loads(path.read_bytes())
            if checksum(path) == key.rsplit('/', 1)[1][:-5] and matches_candidate(manifest):
                saved = True
                break
        if not saved and args.mode == 'find':
            return
        if not saved:
            if 'windows' in platforms and checksum(args.windows) != match(DIGEST, args.checksum, 'Windows bundle checksum'):
                raise ValueError('Windows bundle checksum differs from release CI')
            bundles = {}
            for selector in sorted({pool.get('selector', 'windows') for pool in build_pools.values()}):
                bundle = args.windows if selector == 'windows' else args.linux / f'{selector}.tar'
                if not bundle.is_file():
                    raise ValueError(f'Missing tested runner bundle for {selector}')
                sha = checksum(bundle)
                bundle_key = object_path(revision, f'{selector}-{sha}.{bundle.suffix[1:]}')
                put_object(bucket, bundle_key, bundle, sha)
                bundles[selector] = (f's3://{bucket}/{bundle_key}', sha)
            attempt = f'{os.environ["GITHUB_RUN_ID"]}-{os.environ["GITHUB_RUN_ATTEMPT"]}'
            # Every pool gets the same 90-minute build window within the
            # two-hour OIDC session, including when all 12 pools need new AMIs.
            with ThreadPoolExecutor(max_workers=len(build_pools)) as executor:
                pending = {executor.submit(prepare_image, name, pool, revision, account, region,
                                           *bundles[pool.get('selector', 'windows')], attempt): name
                           for name, pool in build_pools.items()}
                images = {}
                failures = []
                for result in as_completed(pending):
                    name = pending[result]
                    try:
                        images[name] = result.result()
                    except (RuntimeError, ValueError, KeyError, OSError, subprocess.SubprocessError) as error:
                        print(f'{name}: {error}', file=sys.stderr, flush=True)
                        failures.append(name)
                if failures:
                    raise RuntimeError(f'Runner AMI preparation failed for {", ".join(sorted(failures))}')
            manifest = dict(format=1, revision=revision, policy_sha256=policy_sha, pools=images)
            if retained_pools:
                manifest.update(format=2, retained_pools=retained_pools)
            path.write_bytes(canonical(manifest))
            manifest_sha = checksum(path)
            put_object(bucket, manifest_path(revision, manifest_sha), path, manifest_sha)
        manifest = json.loads(path.read_bytes())
        if not matches_candidate(manifest):
            raise RuntimeError('The saved release AMI manifest does not match the selected runner pools')
        with open(os.environ['GITHUB_OUTPUT'], 'a') as output:
            print(f'manifest={checksum(path)}', file=output)
        with open(os.environ['GITHUB_STEP_SUMMARY'], 'a') as summary:
            print('### Verified runner AMIs', file=summary)
            for name, image in manifest['pools'].items():
                print(f'- `{name}` uses `{image["ami"]}` (base `{image["base_ami"]}`).', file=summary)
            for name in retained_pools:
                print(f'- `{name}` retains its currently applied AMI.', file=summary)


if __name__ == '__main__':
    try:
        main()
    except (ValueError, KeyError, RuntimeError, OSError, subprocess.SubprocessError) as error:
        raise SystemExit(str(error))
