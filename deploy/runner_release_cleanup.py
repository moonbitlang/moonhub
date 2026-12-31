#!/usr/bin/env python3
"""Retain active and recent production runner releases and expire owned resources."""
import argparse
from datetime import datetime, timedelta, timezone
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

from runner_release import (
    DIGEST, MANAGED_TAG, SHA, aws, build_policy, canonical, checksum, digest,
    get_object, manifest_path, manifest_pool_set_matches, match,
)


VERSION = r'[1-9][0-9]*'
AMI_RETENTION_DAYS = 90
ARTIFACT_RETENTION_DAYS = 90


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
    if manifest is not None and not manifest_pool_set_matches(manifest, pools):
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
            for ami_id in output_ids:
                if ami_id in cutoff_images:
                    deregister_runner_ami(next(image for image in managed_images if image['ImageId'] == ami_id),
                                          deletable_snapshots)
            deleted_amis.update(output_ids & cutoff_images)
            aws('imagebuilder', 'delete-image', '--image-build-version-arn', build_arn,
                missing=('ResourceNotFoundException',))
            deleted_builds.add(build_arn)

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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--manifest')
    args = parser.parse_args()
    region = match(r'[a-z]{2}-[a-z]+-[1-9]', os.environ['AWS_REGION'], 'AWS region')
    account = match(r'[0-9]{12}', aws('sts', 'get-caller-identity')['Account'], 'AWS account')
    policy = json.loads(os.environ.get('RELEASE_RUNNER_POLICY') or os.environ['RUNNER_RELEASE_POLICY'])
    bucket, pools = build_policy(policy, account, region)
    manifest = None
    if args.manifest:
        revision = match(SHA, os.environ['GITHUB_SHA'], 'release SHA')
        manifest_sha = match(DIGEST, args.manifest, 'runner manifest checksum')
        with tempfile.TemporaryDirectory() as stage:
            path = Path(stage) / 'manifest.json'
            get_object(bucket, manifest_path(revision, manifest_sha), path)
            manifest = json.loads(path.read_bytes())
            if (checksum(path) != manifest_sha or manifest.get('revision') != revision or
                    manifest.get('policy_sha256') != digest(canonical(policy)) or
                    not manifest_pool_set_matches(manifest, pools)):
                raise RuntimeError('The runner cleanup manifest does not match this release policy')
    clean_runner_resources(bucket, pools, manifest, account, region)


if __name__ == '__main__':
    try:
        main()
    except (ValueError, KeyError, RuntimeError, OSError, subprocess.SubprocessError) as error:
        raise SystemExit(str(error))
