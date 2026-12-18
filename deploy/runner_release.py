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
from datetime import datetime, timedelta, timezone


SHA = r'[0-9a-f]{40}'
DIGEST = r'[0-9a-f]{64}'
VERSION = r'[1-9][0-9]*'
POOL = r'[a-z][a-z0-9-]{0,31}'
BUCKET = r'[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]'
IMAGE = r'ami-[0-9a-f]{17}'
ROOT = Path(__file__).resolve().parent
MANAGED_TAG = 'MoonHubRunnerManaged'
AMI_RETENTION_DAYS = 90
ARTIFACT_RETENTION_DAYS = 90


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


def runner_references(images):
    owned = {image['ImageId'] for image in images}
    references = {}
    templates = aws('ec2', 'describe-launch-templates').get('LaunchTemplates', [])
    template_ids = {template.get('LaunchTemplateName'): template['LaunchTemplateId']
                    for template in templates if template.get('LaunchTemplateName')}
    protected = set()
    launch_configuration_names = set()
    warm_pool_instances = set()

    def add_template_reference(spec):
        template_id = spec.get('LaunchTemplateId') or template_ids.get(spec.get('LaunchTemplateName'))
        if template_id:
            references.setdefault(template_id, set()).add(str(spec.get('Version', '$Default')))

    groups = aws('autoscaling', 'describe-auto-scaling-groups').get('AutoScalingGroups', [])
    for group in groups:
        if group.get('LaunchConfigurationName'):
            launch_configuration_names.add(group['LaunchConfigurationName'])
        mixed = group.get('MixedInstancesPolicy', {}).get('LaunchTemplate', {})
        specs = [mixed.get('LaunchTemplateSpecification') or group.get('LaunchTemplate', {})]
        specs.extend(override['LaunchTemplateSpecification'] for override in mixed.get('Overrides', [])
                     if override.get('LaunchTemplateSpecification'))
        for spec in specs:
            add_template_reference(spec)

    if launch_configuration_names:
        for configuration in aws('autoscaling', 'describe-launch-configurations',
                                 '--launch-configuration-names', *sorted(launch_configuration_names)).get(
                                     'LaunchConfigurations', []):
            if configuration.get('ImageId') in owned:
                protected.add(configuration['ImageId'])

    for group in groups:
        if group.get('WarmPoolConfiguration'):
            warm = aws('autoscaling', 'describe-warm-pool', '--auto-scaling-group-name',
                       group['AutoScalingGroupName']).get('Instances', [])
            warm_pool_instances.update(instance['InstanceId'] for instance in warm)

    for fleet in aws('ec2', 'describe-fleets').get('Fleets', []):
        if fleet.get('FleetState') not in (
                'submitted', 'active', 'modifying', 'deleted_running', 'deleted_terminating'):
            continue
        configs = fleet.get('LaunchTemplateConfigs', [])
        for config in configs:
            add_template_reference(config.get('LaunchTemplateSpecification', {}))
            for override in config.get('Overrides', []):
                image_id = override.get('ImageId')
                if image_id in owned:
                    protected.add(image_id)

    for fleet in aws('ec2', 'describe-spot-fleet-requests').get('SpotFleetRequestConfigs', []):
        if fleet.get('SpotFleetRequestState') not in (
                'submitted', 'active', 'modifying', 'cancelled_running', 'cancelled_terminating'):
            continue
        config = fleet.get('SpotFleetRequestConfig', {})
        for launch in config.get('LaunchTemplateConfigs', []):
            add_template_reference(launch.get('LaunchTemplateSpecification', {}))
            for override in launch.get('Overrides', []):
                image_id = override.get('ImageId')
                if image_id in owned:
                    protected.add(image_id)
        for launch in config.get('LaunchSpecifications', []):
            image_id = launch.get('ImageId')
            if image_id in owned:
                protected.add(image_id)

    for template in templates:
        references.setdefault(template['LaunchTemplateId'], set())

    reservations = aws('ec2', 'describe-instances', '--filters',
                       'Name=instance-state-name,Values=pending,running,shutting-down,stopping,stopped').get('Reservations', [])
    protected.update(instance['ImageId'] for reservation in reservations
                     for instance in reservation.get('Instances', []) if instance['ImageId'] in owned)
    protected_instances = {instance['InstanceId'] for reservation in reservations
                           for instance in reservation.get('Instances', [])}
    for image_id in warm_pool_instances - protected_instances:
        result = aws('ec2', 'describe-instances', '--instance-ids', image_id)
        for reservation in result.get('Reservations', []):
            for instance in reservation.get('Instances', []):
                if instance.get('ImageId') in owned:
                    protected.add(instance['ImageId'])
                spec = instance.get('LaunchTemplate', {})
                if spec.get('LaunchTemplateId') in references and spec.get('Version'):
                    references[spec['LaunchTemplateId']].add(str(spec['Version']))
    for reservation in reservations:
        for instance in reservation.get('Instances', []):
            spec = instance.get('LaunchTemplate', {})
            if spec.get('LaunchTemplateId') in references and spec.get('Version'):
                references[spec['LaunchTemplateId']].add(str(spec['Version']))

    for group in aws('autoscaling', 'describe-auto-scaling-groups').get('AutoScalingGroups', []):
        for instance in group.get('Instances', []):
            if instance.get('LifecycleState') != 'InService' or instance.get('HealthStatus') != 'Healthy':
                continue
            if instance.get('InstanceId') in {
                    row['InstanceId'] for reservation in reservations
                    for row in reservation.get('Instances', [])}:
                continue
            result = aws('ec2', 'describe-instances', '--instance-ids', instance['InstanceId'])
            for reservation in result.get('Reservations', []):
                for running in reservation.get('Instances', []):
                    if running.get('ImageId') in owned:
                        protected.add(running['ImageId'])
                    spec = running.get('LaunchTemplate', {})
                    if spec.get('LaunchTemplateId') in references and spec.get('Version'):
                        references[spec['LaunchTemplateId']].add(str(spec['Version']))

    deletable = []
    versions_by_template = {}
    for template_id, referenced in references.items():
        rows = aws('ec2', 'describe-launch-template-versions', '--launch-template-id', template_id).get(
            'LaunchTemplateVersions', [])
        by_number = {str(row['VersionNumber']): row for row in rows}
        latest = max((int(number) for number in by_number), default=0)
        defaults = {str(row['VersionNumber']) for row in rows if row.get('DefaultVersion')}
        protected_versions = set(defaults) | {str(latest)}
        for version in referenced:
            if version == '$Latest':
                protected_versions.add(str(latest))
            elif version == '$Default':
                protected_versions.update(defaults)
            else:
                protected_versions.add(version)

        release_versions = [row for row in rows if re.fullmatch(
            rf'MoonHub {SHA} from {VERSION}', row.get('VersionDescription', ''))]
        release_versions.sort(key=lambda row: int(row['VersionNumber']), reverse=True)
        protected_versions.update(str(row['VersionNumber']) for row in release_versions[:2])

        for version in protected_versions:
            image_id = by_number.get(version, {}).get('LaunchTemplateData', {}).get('ImageId')
            if image_id in owned:
                protected.add(image_id)
        deletable_versions = []
        for row in rows:
            version = str(row['VersionNumber'])
            image_id = row.get('LaunchTemplateData', {}).get('ImageId')
            if (image_id in owned and version not in protected_versions and
                    re.fullmatch(rf'MoonHub {SHA} from {VERSION}', row.get('VersionDescription', ''))):
                deletable_versions.append((version, image_id))
        delete_ids = {image_id for _, image_id in deletable_versions}
        if delete_ids and delete_ids.issubset(owned - protected):
            versions_by_template[template_id] = deletable_versions
        else:
            protected.update(delete_ids)
    for template_id, versions in versions_by_template.items():
        deletable.extend((template_id, version, image_id) for version, image_id in versions)
    return protected, deletable


def clean_runner_resources(bucket, pools, manifest, account, region):
    if manifest is not None and set(manifest.get('pools', {})) != set(pools):
        raise RuntimeError('Cleanup policy does not match the verified runner manifest')
    cutoff = datetime.now(timezone.utc) - timedelta(days=AMI_RETENTION_DAYS)
    images = aws('ec2', 'describe-images', '--owners', 'self', '--include-disabled', '--filters',
                 'Name=tag:MoonHubRunnerPool,Values=' + ','.join(sorted(pools))).get('Images', [])
    by_pool = {name: [] for name in pools}
    for image in images:
        tags = {tag['Key']: tag['Value'] for tag in image.get('Tags', [])}
        pool = tags.get('MoonHubRunnerPool')
        if (pool in by_pool and re.fullmatch(SHA, tags.get('MoonHubRelease', '')) and
                re.fullmatch(DIGEST, tags.get('MoonHubRuntimeSHA256', ''))):
            by_pool[pool].append(image)
    managed_images = [image for rows in by_pool.values() for image in rows]
    all_images = aws('ec2', 'describe-images', '--owners', 'self', '--include-disabled').get('Images', [])
    all_image_ids = {image['ImageId'] for image in all_images}
    protected, template_versions = runner_references(managed_images)
    auto_scaling_groups = aws('autoscaling', 'describe-auto-scaling-groups').get('AutoScalingGroups', [])
    auto_scaling_instances = {instance['InstanceId'] for group in auto_scaling_groups
                              for instance in group.get('Instances', [])}
    if manifest is not None:
        protected.update(entry['ami'] for entry in manifest['pools'].values())
    for rows in by_pool.values():
        rows.sort(key=lambda image: image.get('CreationDate', ''), reverse=True)
        protected.update(image['ImageId'] for image in rows[:2])

    cutoff_images = {image['ImageId'] for image in managed_images if image['ImageId'] not in protected and
                     image.get('State') == 'available' and
                     datetime.fromisoformat(image['CreationDate'].replace('Z', '+00:00')) < cutoff}
    snapshot_references = {}
    for image in all_images:
        for mapping in image.get('BlockDeviceMappings', []):
            snapshot = mapping.get('Ebs', {}).get('SnapshotId')
            if snapshot:
                snapshot_references.setdefault(snapshot, set()).add(image['ImageId'])
    for image_id in auto_scaling_instances:
        if image_id in all_image_ids:
            continue
        result = aws('ec2', 'describe-instances', '--instance-ids', image_id)
        for reservation in result.get('Reservations', []):
            for instance in reservation.get('Instances', []):
                for mapping in instance.get('BlockDeviceMappings', []):
                    snapshot = mapping.get('Ebs', {}).get('SnapshotId')
                    if snapshot:
                        snapshot_references.setdefault(snapshot, set()).add(instance['ImageId'])
    deletable_snapshots = {snapshot for snapshot, image_ids in snapshot_references.items()
                           if image_ids.issubset(cutoff_images)}
    versions_by_template = {}
    for template_id, version, image_id in template_versions:
        if image_id in cutoff_images:
            versions_by_template.setdefault(template_id, []).append(version)
    for template_id, versions in versions_by_template.items():
        for offset in range(0, len(versions), 200):
            result = aws('ec2', 'delete-launch-template-versions', '--launch-template-id', template_id,
                         '--versions', *versions[offset:offset + 200])
            if result.get('UnsuccessfullyDeletedLaunchTemplateVersions'):
                raise RuntimeError(f'Could not remove obsolete runner versions from {template_id}')

    resources = {}
    for item in aws('imagebuilder', 'list-images', '--owner', 'Self').get('imageVersionList', []):
        resource = item.get('name', '')
        pool = next((name for name in pools if re.fullmatch(
            rf'moonhub-{re.escape(name)}-[0-9a-f]{{20}}', resource)), None)
        expected = f'arn:aws:imagebuilder:{region}:{account}:image/{resource}/1.0.0'
        if pool is not None and item.get('arn') == expected:
            resources[resource] = expected

    deleted_amis = set()
    deleted_builds = set()
    build_revisions = {}
    for resource, image_arn in resources.items():
        builds = aws('imagebuilder', 'list-image-build-versions', '--image-version-arn', image_arn).get(
            'imageSummaryList', [])
        for build in builds:
            build_arn = build['arn']
            result = aws('imagebuilder', 'get-image', '--image-build-version-arn', build_arn).get('image', {})
            created = result.get('dateCreated')
            status = result.get('state', {}).get('status')
            tags = result.get('tags', {})
            release_revision = tags.get('MoonHubRelease') if isinstance(tags, dict) else None
            if release_revision and re.fullmatch(SHA, release_revision):
                build_revisions[build_arn] = release_revision
            if not created:
                continue
            expired = datetime.fromisoformat(created.replace('Z', '+00:00')) < cutoff
            output_ids = {output['image'] for output in result.get('outputResources', {}).get('amis', [])
                          if output.get('region') == region and output.get('accountId') == account}
            if expired and status not in ('AVAILABLE', 'FAILED', 'CANCELLED', 'DELETED', 'DEPRECATED', 'DISABLED'):
                aws('imagebuilder', 'cancel-image-creation', '--image-build-version-arn', build_arn,
                    missing=('ResourceNotFoundException',))
                continue
            if (not expired or status not in ('AVAILABLE', 'FAILED', 'CANCELLED', 'DELETED', 'DEPRECATED', 'DISABLED') or
                    (manifest is not None and build_arn in {
                        entry.get('image_build') for entry in manifest['pools'].values()})):
                continue
            if status == 'AVAILABLE' and not output_ids:
                continue
            existing_output_ids = output_ids & all_image_ids
            if existing_output_ids and not existing_output_ids.issubset(cutoff_images):
                continue
            if not re.fullmatch(
                    rf'arn:aws:imagebuilder:{re.escape(region)}:{account}:image/{re.escape(resource)}/1\.0\.0/[1-9][0-9]*',
                    build_arn):
                continue
            aws('imagebuilder', 'delete-image', '--image-build-version-arn', build_arn,
                missing=('ResourceNotFoundException',))
            deleted_builds.add(build_arn)
            for ami_id in output_ids:
                if ami_id in cutoff_images:
                    deregister_runner_ami(next(image for image in managed_images if image['ImageId'] == ami_id),
                                          deletable_snapshots)
            deleted_amis.update(output_ids & cutoff_images)

    for resource in resources:
        remaining = aws('imagebuilder', 'list-image-build-versions', '--image-version-arn',
                        f'arn:aws:imagebuilder:{region}:{account}:image/{resource}/1.0.0').get(
                            'imageSummaryList', [])
        if remaining:
            continue
        aws('imagebuilder', 'delete-image-recipe', '--image-recipe-arn',
            f'arn:aws:imagebuilder:{region}:{account}:image-recipe/{resource}/1.0.0',
            missing=('ResourceNotFoundException',))
        aws('imagebuilder', 'delete-component', '--component-build-version-arn',
            f'arn:aws:imagebuilder:{region}:{account}:component/{resource}/1.0.0/1',
            missing=('ResourceNotFoundException',))

    all_snapshots = aws('ec2', 'describe-snapshots', '--owner-ids', account, '--filters',
                        f'Name=tag:{MANAGED_TAG},Values=true').get('Snapshots', [])
    remaining_images = aws('ec2', 'describe-images', '--owners', 'self', '--include-disabled').get('Images', [])
    referenced_snapshots = {mapping['Ebs']['SnapshotId'] for image in remaining_images
                            for mapping in image.get('BlockDeviceMappings', [])
                            if mapping.get('Ebs', {}).get('SnapshotId')}
    for image_id in auto_scaling_instances:
        result = aws('ec2', 'describe-instances', '--instance-ids', image_id)
        for reservation in result.get('Reservations', []):
            for instance in reservation.get('Instances', []):
                referenced_snapshots.update(mapping['Ebs']['SnapshotId']
                                            for mapping in instance.get('BlockDeviceMappings', [])
                                            if mapping.get('Ebs', {}).get('SnapshotId'))
    for snapshot in all_snapshots:
        tags = {tag['Key']: tag['Value'] for tag in snapshot.get('Tags', [])}
        if (tags.get('MoonHubRunnerSnapshot') == 'true' and
                snapshot['SnapshotId'] not in referenced_snapshots and
                datetime.fromisoformat(snapshot['StartTime'].replace('Z', '+00:00')) < cutoff):
            aws('ec2', 'delete-snapshot', '--snapshot-id', snapshot['SnapshotId'])

    retained_revisions = {tag['Value'] for image in managed_images if image['ImageId'] not in deleted_amis
                          for tag in image.get('Tags', []) if tag.get('Key') == 'MoonHubRelease'}
    retained_revisions.update(revision for build_arn, revision in build_revisions.items()
                              if build_arn not in deleted_builds)
    if manifest is not None:
        retained_revisions.add(manifest['revision'])
    expired = datetime.now(timezone.utc) - timedelta(days=ARTIFACT_RETENTION_DAYS)
    deleted_objects = 0
    versioning = aws('s3api', 'get-bucket-versioning', '--bucket', bucket).get('Status')
    versioned = versioning in ('Enabled', 'Suspended')
    listing = aws('s3api', 'list-object-versions' if versioned else 'list-objects-v2',
                  '--bucket', bucket, '--prefix', 'moonhub-runner-releases/')
    while True:
        items = listing.get('Versions', []) if versioned else listing.get('Contents', [])
        if versioned:
            items += listing.get('DeleteMarkers', [])
        for item in items:
            parts = item['Key'].removeprefix('moonhub-runner-releases/').split('/', 1)
            if len(parts) != 2 or parts[0] in retained_revisions:
                continue
            if datetime.fromisoformat(item['LastModified'].replace('Z', '+00:00')) < expired:
                arguments = ['--bucket', bucket, '--key', item['Key']]
                if versioned:
                    arguments.extend(('--version-id', item['VersionId']))
                aws('s3api', 'delete-object', *arguments)
                deleted_objects += 1
        if not listing.get('IsTruncated'):
            break
        if versioned:
            key_marker = listing.get('NextKeyMarker')
            version_marker = listing.get('NextVersionIdMarker')
            if not key_marker:
                raise RuntimeError('S3 version listing was truncated without continuation markers')
            continuation = ['--key-marker', key_marker]
            if version_marker:
                continuation.extend(('--version-id-marker', version_marker))
            listing = aws('s3api', 'list-object-versions', '--bucket', bucket,
                          '--prefix', 'moonhub-runner-releases/', *continuation)
        else:
            continuation = listing.get('NextContinuationToken')
            if not continuation:
                raise RuntimeError('S3 object listing was truncated without a continuation token')
            listing = aws('s3api', 'list-objects-v2', '--bucket', bucket,
                          '--prefix', 'moonhub-runner-releases/', '--continuation-token', continuation)
    print(f'Runner cleanup removed {len(deleted_amis)} AMIs and '
          f'{deleted_objects} expired release objects', flush=True)


def deregister_runner_ami(image, deletable_snapshots):
    snapshots = {mapping.get('Ebs', {}).get('SnapshotId') for mapping in image.get('BlockDeviceMappings', [])}
    snapshots.intersection_update(deletable_snapshots)
    if snapshots:
        tags = {tag['Key']: tag['Value'] for tag in image.get('Tags', [])}
        ownership = [dict(Key=key, Value=value) for key, value in tags.items()
                     if key in ('MoonHubRelease', 'MoonHubRunnerPool', 'MoonHubRuntimeSHA256')]
        ownership.extend((dict(Key=MANAGED_TAG, Value='true'),
                          dict(Key='MoonHubRunnerSnapshot', Value='true')))
        aws('ec2', 'create-tags', request=dict(Resources=sorted(snapshots), Tags=ownership))
    result = aws('ec2', 'deregister-image', '--image-id', image['ImageId'], '--delete-associated-snapshots',
                 missing=('InvalidAMIID.NotFound',))
    if result is None:
        return
    failures = [entry for entry in result.get('DeleteSnapshotResults', [])
                if entry.get('ReturnCode') not in ('success', 'skipped')]
    if failures:
        raise RuntimeError(f'Could not delete all snapshots for {image["ImageId"]}')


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
            aws('ec2', 'create-tags', request=dict(Resources=available, Tags=[
                dict(Key='MoonHubImageBuilderBuildArn', Value=image_arn)]))
            return dict(ami=match(IMAGE, available[0], 'built AMI'), base_ami=pool['base_ami'],
                        platform=pool['platform'], bundle_sha256=bundle_sha, image_build=image_arn)
        if state in ('FAILED', 'CANCELLED', 'DELETED', 'DEPRECATED', 'DISABLED'):
            raise RuntimeError(f'{name} image build {state}: {result["state"].get("reason", "")}. Inspect {image_arn}.')
        wait(30)
    raise TimeoutError(f'{name} Image Builder still running: {image_arn}; release retry can resume it')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('mode', choices=['find', 'build', 'cleanup'])
    parser.add_argument('--windows', type=Path)
    parser.add_argument('--linux', type=Path)
    parser.add_argument('--checksum')
    parser.add_argument('--manifest')
    args = parser.parse_args()
    if args.mode == 'build' and (args.windows is None or args.linux is None or args.checksum is None):
        parser.error('build needs --windows, --linux and --checksum')
    revision = match(SHA, os.environ['GITHUB_SHA'], 'release SHA')
    region = match(r'[a-z]{2}-[a-z]+-[1-9]', os.environ['AWS_REGION'], 'AWS region')
    account = match(r'[0-9]{12}', aws('sts', 'get-caller-identity')['Account'], 'AWS account')
    policy = json.loads(os.environ['RUNNER_RELEASE_POLICY'])
    bucket, pools = build_policy(policy, account, region)
    prefix = object_path(revision, '')
    if args.mode == 'cleanup':
        manifest = None
        if args.manifest:
            manifest_sha = match(DIGEST, args.manifest, 'runner manifest checksum')
            with tempfile.TemporaryDirectory() as stage:
                path = Path(stage) / 'manifest.json'
                get_object(bucket, manifest_path(revision, manifest_sha), path)
                manifest = json.loads(path.read_bytes())
                if (checksum(path) != manifest_sha or manifest.get('format') != 1 or
                        manifest.get('revision') != revision or
                        manifest.get('policy_sha256') != digest(canonical(policy)) or
                        set(manifest.get('pools', {})) != set(pools)):
                    raise RuntimeError('The runner cleanup manifest does not match this release policy')
        clean_runner_resources(bucket, pools, manifest, account, region)
        return

    objects = aws('s3api', 'list-objects-v2', '--bucket', bucket, '--prefix', prefix)
    saved_manifests = [item['Key'] for item in objects.get('Contents', [])
                       if re.fullmatch(re.escape(prefix) + DIGEST + r'\.json', item['Key'])]
    with tempfile.TemporaryDirectory() as stage:
        path = Path(stage) / 'manifest.json'
        saved = False
        for key in saved_manifests:
            get_object(bucket, key, path)
            manifest = json.loads(path.read_bytes())
            if (checksum(path) == key.rsplit('/', 1)[1][:-5] and manifest.get('format') == 1 and
                    manifest.get('revision') == revision and manifest.get('policy_sha256') == digest(canonical(policy)) and
                    set(manifest.get('pools', {})) == set(pools)):
                saved = True
                break
        if not saved and args.mode == 'find':
            return
        if not saved:
            if checksum(args.windows) != match(DIGEST, args.checksum, 'Windows bundle checksum'):
                raise ValueError('Windows bundle checksum differs from release CI')
            bundles = {}
            for selector in sorted({pool.get('selector', 'windows') for pool in pools.values()}):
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
            with ThreadPoolExecutor(max_workers=len(pools)) as executor:
                pending = {executor.submit(prepare_image, name, pool, revision, account, region,
                                           *bundles[pool.get('selector', 'windows')], attempt): name
                           for name, pool in pools.items()}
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
            path.write_bytes(canonical(dict(format=1, revision=revision, policy_sha256=digest(canonical(policy)),
                                            pools=images)))
            manifest_sha = checksum(path)
            put_object(bucket, manifest_path(revision, manifest_sha), path, manifest_sha)
        manifest = json.loads(path.read_bytes())
        if (manifest['format'] != 1 or manifest['revision'] != revision or manifest['policy_sha256'] != digest(canonical(policy))
                or set(manifest['pools']) != set(pools)):
            raise RuntimeError('The saved release AMI manifest does not match this release policy')
        with open(os.environ['GITHUB_OUTPUT'], 'a') as output:
            print(f'manifest={checksum(path)}', file=output)
        with open(os.environ['GITHUB_STEP_SUMMARY'], 'a') as summary:
            print('### Verified runner AMIs', file=summary)
            for name, image in manifest['pools'].items():
                print(f'- `{name}` uses `{image["ami"]}` (base `{image["base_ami"]}`).', file=summary)


if __name__ == '__main__':
    try:
        main()
    except (ValueError, KeyError, RuntimeError, OSError, subprocess.SubprocessError) as error:
        raise SystemExit(str(error))
