import json
import subprocess
from datetime import datetime, timedelta, timezone
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'deploy'))
import production_runner_release as production
import runner_release as release


REVISION = 'a' * 40
MANIFEST = 'b' * 64
ACCOUNT = '123456789012'
REGION = 'us-west-2'
LINUX = {'platform': 'Linux', 'base_ami': 'ami-' + '0' * 17,
         'infrastructure': f'arn:aws:imagebuilder:{REGION}:{ACCOUNT}:infrastructure-configuration/linux',
         'base_task_image': f'{ACCOUNT}.dkr.ecr.{REGION}.amazonaws.com/moonhub-release/runner-base:base',
         'base_task_id': 'sha256:' + '0' * 64,
         'disk_gib': 40, 'root_device': '/dev/sda1', 'selector': 'ubuntu-22.04'}
WINDOWS = {'platform': 'Windows', 'base_ami': 'ami-' + '1' * 17,
           'disk_gib': 120,
           'infrastructure': f'arn:aws:imagebuilder:{REGION}:{ACCOUNT}:infrastructure-configuration/windows'}


class ImageBuilderTest(unittest.TestCase):
    def test_linux_base_task_image_accepts_immutable_manifest_reference(self):
        references = [
            '123456789012.dkr.ecr.us-west-2.amazonaws.com/moonhub-release/runner-base:immutable-v2',
            '123456789012.dkr.ecr.us-west-2.amazonaws.com/moonhub-release/runner-base@sha256:' + '2' * 64,
        ]
        config_id = 'sha256:' + '3' * 64
        for reference in references:
            with self.subTest(reference=reference):
                image = dict(LINUX, base_task_image=reference, base_task_id=config_id)
                _, pools = release.build_policy(
                    dict(bucket='runner', pools={'linux': image, 'windows': WINDOWS}),
                    ACCOUNT,
                    REGION,
                )

                self.assertEqual(pools['linux']['base_task_image'], reference)
                self.assertEqual(pools['linux']['base_task_id'], config_id)
                self.assertNotEqual(config_id, reference.rsplit('@', 1)[-1])
                document = release.component(image, REVISION, 's3://runner/bundle', MANIFEST, REGION)
                build = document['phases'][0]
                commands = build['steps'][1]['inputs']['commands']
                self.assertIn('docker inspect --type image --format', json.dumps(build))
                self.assertIn(config_id, json.dumps(build))
                self.assertIn('ID mismatch. Expected %s, got %s.', commands[3])
                self.assertIn('docker login --username AWS', commands[2])
                self.assertIn('DOCKER_CONFIG=$docker_config', commands[2])
                self.assertIn("trap 'rm -rf --", commands[2])
                self.assertIn(f'docker pull {reference}', commands[2])
                self.assertIn(f'docker logout {ACCOUNT}.dkr.ecr.{REGION}.amazonaws.com', commands[2])

    def test_linux_base_task_image_rejects_invalid_immutable_reference(self):
        image = dict(LINUX, base_task_image='runner@sha256:' + 'z' * 64)

        with self.assertRaisesRegex(ValueError, 'preloaded Linux task image'):
            release.build_policy(
                dict(bucket='runner', pools={'linux': image, 'windows': WINDOWS}),
                ACCOUNT,
                REGION,
            )

    def test_linux_base_task_image_must_use_account_ecr(self):
        image = dict(LINUX, base_task_image='public.ecr.aws/moonhub/runner:base')

        with self.assertRaisesRegex(ValueError, 'regional ECR repository'):
            release.build_policy(
                dict(bucket='runner', pools={'linux': image, 'windows': WINDOWS}),
                ACCOUNT,
                REGION,
            )

    def test_exact_artifact_is_installed_and_tested_on_cold_boot(self):
        for pool in (LINUX, WINDOWS):
            document = release.component(pool, REVISION, 's3://runner/bundle', MANIFEST, REGION)
            build, test = document['phases']
            self.assertEqual(build['steps'][0]['inputs'][0]['source'], 's3://runner/bundle')
            self.assertIn(MANIFEST, json.dumps(build))
            if pool['platform'] == 'Linux':
                install = build['steps'][1]['inputs']['commands'][-3]
                self.assertNotIn('{{', json.dumps(document))
                self.assertIn('docker inspect --type image --format', json.dumps(document))
                self.assertIn('base64 -d | bash -s --', install)
                task_probe = next(command for command in test['steps'][0]['inputs']['commands']
                                  if '--probe-environment' in command)
                self.assertIn('55s docker run --rm --network none --privileged', task_probe)
                self.assertIn('--volume /var/lib/docker', task_probe)
                self.assertIn(f'moonhub-linux-ci:release-{REVISION} --linux-ci --probe-environment', task_probe)
                self.assertNotIn('--entrypoint', task_probe)
                xxd_probe = next(command for command in test['steps'][0]['inputs']['commands']
                                 if 'xxd -r -p' in command)
                self.assertIn(f'--user 10001:10001 --entrypoint bash moonhub-linux-ci:release-{REVISION}', xxd_probe)
            else:
                self.assertIn('AWS CLI MSI checksum mismatch', json.dumps(build))
                self.assertIn('$awsCliReady = ($LASTEXITCODE -eq 0', json.dumps(build))
                self.assertIn('Get-Command aws.exe -ErrorAction SilentlyContinue', json.dumps(build))
                self.assertIn('aws.exe --version', json.dumps(test))
                self.assertIn('-ProbeJobTools', json.dumps(test))
                self.assertIn('execute --probe-environment', json.dumps(test))
            self.assertIn('assignment_version', json.dumps(test))
            self.assertIn('capabilities', json.dumps(test))
            self.assertEqual(test['name'], 'test')
        with self.assertRaises(ValueError):
            release.build_policy(dict(bucket='runner', pools={'linux': LINUX, 'windows': WINDOWS}),
                                 ACCOUNT, 'us-west-1')

    def test_reuses_available_build_and_does_not_trust_another_region(self):
        calls = []
        def aws(service, action, *args, **kwargs):
            calls.append((action, kwargs.get('request', {})))
            if action == 'list-image-build-versions':
                return {'imageSummaryList': [{'arn': 'build-1', 'state': {'status': 'AVAILABLE'}}]}
            if action == 'get-image':
                return {'image': {'state': {'status': 'AVAILABLE'}, 'outputResources': {'amis': [
                    {'accountId': ACCOUNT, 'region': 'us-west-1', 'image': 'ami-' + '9' * 17},
                    {'accountId': ACCOUNT, 'region': REGION, 'image': 'ami-' + 'a' * 17},
                ]}}}
            return {}
        with patch.object(release, 'aws', aws):
            found = release.prepare_image('linux', LINUX, REVISION, ACCOUNT, REGION, 's3://runner/bundle', MANIFEST, '10-2')
        self.assertEqual(found['ami'], 'ami-' + 'a' * 17)
        self.assertEqual(found['image_build'], 'build-1')
        self.assertNotIn('create-image', [call[0] for call in calls])
        self.assertNotIn('create-tags', [call[0] for call in calls])
        self.assertEqual(calls[1][1]['amiTags']['MoonHubRelease'], REVISION)
        self.assertTrue(calls[1][1]['blockDeviceMappings'][0]['ebs']['encrypted'])
        self.assertEqual(calls[1][1]['additionalInstanceConfiguration'],
                         {'systemsManagerAgent': {'uninstallAfterBuild': False}})

    def test_failed_cold_boot_prevents_a_release_ami(self):
        def aws(service, action, *args, **kwargs):
            if action == 'create-image-recipe':
                self.assertNotIn('additionalInstanceConfiguration', kwargs['request'])
            if action == 'create-image':
                self.assertTrue(kwargs['request']['imageTestsConfiguration']['imageTestsEnabled'])
                return {'imageBuildVersionArn': 'failed-build'}
            if action == 'get-image':
                return {'image': {'state': {'status': 'FAILED', 'reason': 'cold boot failure'}}}
            return {}
        with patch.object(release, 'aws', aws), self.assertRaisesRegex(RuntimeError, 'cold boot failure'):
            release.prepare_image('windows', WINDOWS, REVISION, ACCOUNT, REGION, 's3://runner/bundle', MANIFEST, '10-2')

    def test_manifest_key_is_immutable_per_verified_checksum(self):
        policy = {'pools': {'linux': LINUX, 'windows': WINDOWS}}
        self.assertEqual(release.manifest_path(REVISION, MANIFEST),
                         f'moonhub-runner-releases/{REVISION}/{MANIFEST}.json')
        self.assertNotEqual(release.manifest_path(REVISION, MANIFEST),
                            release.manifest_path(REVISION, 'c' * 64))

    def test_cleanup_protects_live_and_recent_images_and_removes_only_expired_managed_resources(self):
        now = datetime.now(timezone.utc)
        old = lambda number: (now - timedelta(days=number)).isoformat().replace('+00:00', 'Z')
        image_rows = []
        for number in range(1, 5):
            image_rows.append({
                'ImageId': f'ami-{number:017x}',
                'State': 'available',
                'CreationDate': old(120 - number),
                'Tags': [
                    {'Key': 'MoonHubRelease', 'Value': f'{number:040x}'},
                    {'Key': 'MoonHubRunnerPool', 'Value': 'windows'},
                    {'Key': 'MoonHubRuntimeSHA256', 'Value': f'{number:064x}'},
                ],
            })
        calls = []
        template_versions = [
            {'VersionNumber': 1, 'DefaultVersion': True,
             'VersionDescription': f'MoonHub {1:040x} from 1',
             'LaunchTemplateData': {'ImageId': image_rows[0]['ImageId']}},
            {'VersionNumber': 2, 'VersionDescription': f'MoonHub {2:040x} from 1',
             'LaunchTemplateData': {'ImageId': image_rows[1]['ImageId']}},
        ]
        fleet_template_id = 'lt-' + '2' * 17

        def aws(service, action, *args, **kwargs):
            calls.append((service, action, args, kwargs))
            if (service, action) == ('ec2', 'describe-images') and '--owners' in args:
                return {'Images': image_rows}
            if (service, action) == ('autoscaling', 'describe-auto-scaling-groups'):
                return {'AutoScalingGroups': [
                    {'LaunchTemplate': {'LaunchTemplateId': 'lt-' + '1' * 17, 'Version': '1'}},
                    {'LaunchConfigurationName': 'release-windows-legacy'},
                    {'AutoScalingGroupName': 'release-windows-warm',
                     'WarmPoolConfiguration': {'MinSize': 1}},
                ]}
            if (service, action) == ('autoscaling', 'describe-launch-configurations'):
                return {'LaunchConfigurations': [{'LaunchConfigurationName': 'release-windows-legacy',
                                                  'ImageId': image_rows[3]['ImageId']}]}
            if (service, action) == ('autoscaling', 'describe-warm-pool'):
                return {'Instances': [{'InstanceId': 'i-' + 'a' * 17}]}
            if (service, action) == ('ec2', 'describe-launch-templates'):
                return {'LaunchTemplates': [{'LaunchTemplateId': 'lt-' + '1' * 17}]}
            if (service, action) == ('ec2', 'describe-fleets'):
                return {'Fleets': [{'FleetState': 'deleted_running', 'LaunchTemplateConfigs': [
                    {'LaunchTemplateSpecification': {'LaunchTemplateId': fleet_template_id, 'Version': '$Latest'}}]}]}
            if (service, action) == ('ec2', 'describe-spot-fleet-requests'):
                return {'SpotFleetRequestConfigs': []}
            if (service, action) == ('ec2', 'describe-instances'):
                if '--instance-ids' in args:
                    return {'Reservations': [{'Instances': [{'ImageId': image_rows[3]['ImageId'],
                                                             'LaunchTemplate': {'LaunchTemplateId': fleet_template_id,
                                                                                'Version': '1'}}]}]}
                return {'Reservations': []}
            if (service, action) == ('ec2', 'describe-launch-template-versions'):
                if args[args.index('--launch-template-id') + 1] == fleet_template_id:
                    return {'LaunchTemplateVersions': [{'VersionNumber': 1, 'DefaultVersion': True,
                                                        'LaunchTemplateData': {'ImageId': image_rows[3]['ImageId']}}]}
                return {'LaunchTemplateVersions': template_versions}
            if (service, action) == ('imagebuilder', 'list-images'):
                return {'imageVersionList': []}
            if (service, action) == ('ec2', 'describe-snapshots'):
                return {'Snapshots': []}
            if (service, action) == ('s3api', 'list-objects-v2'):
                return {'Contents': []}
            return {}

        manifest = {'revision': 'a' * 40, 'pools': {'windows': {'ami': image_rows[2]['ImageId']}}}
        with patch.object(release, 'aws', aws):
            release.clean_runner_resources('runner', {'windows': {}}, manifest, ACCOUNT, REGION)

        deleted_amis = [call for call in calls if call[1] == 'deregister-image']
        self.assertEqual(deleted_amis, [])
        self.assertFalse(any(call[1] == 'delete-launch-template-versions' for call in calls))
        described_templates = [call[2][call[2].index('--launch-template-id') + 1]
                               for call in calls if call[1] == 'describe-launch-template-versions']
        self.assertIn(fleet_template_id, described_templates)
        warm_instance_checks = [call for call in calls if call[1] == 'describe-instances' and
                                '--instance-ids' in call[2]]
        self.assertTrue(warm_instance_checks)

    def test_cleanup_expires_old_amis_and_release_objects_after_protection_checks(self):
        now = datetime.now(timezone.utc)
        image = {
            'ImageId': 'ami-' + '4' * 17,
            'State': 'available',
            'CreationDate': (now - timedelta(days=120)).isoformat().replace('+00:00', 'Z'),
            'BlockDeviceMappings': [],
            'Tags': [
                {'Key': 'MoonHubRelease', 'Value': '4' * 40},
                {'Key': 'MoonHubRunnerPool', 'Value': 'windows'},
                {'Key': 'MoonHubRuntimeSHA256', 'Value': '4' * 64},
            ],
        }
        recent_images = [dict(image, ImageId=f'ami-{number:017x}',
                              CreationDate=(now - timedelta(days=number)).isoformat().replace('+00:00', 'Z'),
                              Tags=[dict(tag) for tag in image['Tags']])
                         for number in (5, 6)]
        old_object = {'Key': f'moonhub-runner-releases/{"5" * 40}/bundle.zip',
                      'LastModified': (now - timedelta(days=120)).isoformat().replace('+00:00', 'Z')}
        calls = []

        def aws(service, action, *args, **kwargs):
            calls.append((service, action, args, kwargs))
            if (service, action) == ('ec2', 'describe-images') and '--owners' in args:
                return {'Images': [image, *recent_images]}
            if (service, action) == ('autoscaling', 'describe-auto-scaling-groups'):
                return {'AutoScalingGroups': []}
            if (service, action) == ('ec2', 'describe-launch-templates'):
                return {'LaunchTemplates': []}
            if (service, action) == ('ec2', 'describe-fleets'):
                return {'Fleets': []}
            if (service, action) == ('ec2', 'describe-spot-fleet-requests'):
                return {'SpotFleetRequestConfigs': []}
            if (service, action) == ('ec2', 'describe-instances'):
                return {'Reservations': []}
            if (service, action) == ('imagebuilder', 'list-images'):
                return {'imageVersionList': []}
            if (service, action) == ('ec2', 'describe-snapshots'):
                return {'Snapshots': []}
            if (service, action) == ('s3api', 'get-bucket-versioning'):
                return {'Status': 'Enabled'}
            if (service, action) == ('s3api', 'list-object-versions'):
                return {'Versions': [dict(old_object, VersionId='version-1')], 'DeleteMarkers': []}
            return {}

        with patch.object(release, 'aws', aws):
            release.clean_runner_resources('runner', {'windows': {}}, None, ACCOUNT, REGION)
        actions = [(service, action) for service, action, _, _ in calls]
        self.assertNotIn(('ec2', 'deregister-image'), actions)
        self.assertIn(('s3api', 'delete-object'), actions)

    def test_cleanup_uses_unversioned_s3_listing_when_bucket_versioning_is_disabled(self):
        now = datetime.now(timezone.utc)
        image = {
            'ImageId': 'ami-' + '4' * 17,
            'State': 'available',
            'CreationDate': (now - timedelta(days=120)).isoformat().replace('+00:00', 'Z'),
            'BlockDeviceMappings': [],
            'Tags': [
                {'Key': 'MoonHubRelease', 'Value': '4' * 40},
                {'Key': 'MoonHubRunnerPool', 'Value': 'windows'},
                {'Key': 'MoonHubRuntimeSHA256', 'Value': '4' * 64},
            ],
        }
        recent_images = [dict(image, ImageId=f'ami-{number:017x}',
                              CreationDate=(now - timedelta(days=number)).isoformat().replace('+00:00', 'Z'),
                              Tags=[dict(tag) for tag in image['Tags']])
                         for number in (5, 6)]
        old_object = {'Key': f'moonhub-runner-releases/{"5" * 40}/bundle.zip',
                      'LastModified': (now - timedelta(days=120)).isoformat().replace('+00:00', 'Z')}
        calls = []

        def aws(service, action, *args, **kwargs):
            calls.append((service, action, args, kwargs))
            if (service, action) == ('ec2', 'describe-images'):
                return {'Images': [image, *recent_images]}
            if (service, action) == ('autoscaling', 'describe-auto-scaling-groups'):
                return {'AutoScalingGroups': []}
            if (service, action) == ('ec2', 'describe-launch-templates'):
                return {'LaunchTemplates': []}
            if (service, action) == ('ec2', 'describe-fleets'):
                return {'Fleets': []}
            if (service, action) == ('ec2', 'describe-spot-fleet-requests'):
                return {'SpotFleetRequestConfigs': []}
            if (service, action) == ('ec2', 'describe-instances'):
                return {'Reservations': []}
            if (service, action) == ('imagebuilder', 'list-images'):
                return {'imageVersionList': []}
            if (service, action) == ('ec2', 'describe-snapshots'):
                return {'Snapshots': []}
            if (service, action) == ('s3api', 'get-bucket-versioning'):
                return {}
            if (service, action) == ('s3api', 'list-objects-v2'):
                return {'Contents': [old_object], 'IsTruncated': False}
            return {}

        with patch.object(release, 'aws', aws):
            release.clean_runner_resources('runner', {'windows': {}}, None, ACCOUNT, REGION)

        self.assertIn(('s3api', 'list-objects-v2'), [(service, action) for service, action, _, _ in calls])
        self.assertNotIn(('s3api', 'list-object-versions'), [(service, action) for service, action, _, _ in calls])

    def test_cleanup_follows_s3_version_markers_and_ignores_current_revisions(self):
        now = datetime.now(timezone.utc)
        old_object = {'Key': f'moonhub-runner-releases/{"5" * 40}/bundle.zip',
                      'LastModified': (now - timedelta(days=120)).isoformat().replace('+00:00', 'Z')}
        calls = []

        def aws(service, action, *args, **kwargs):
            calls.append((service, action, args, kwargs))
            if (service, action) == ('ec2', 'describe-images'):
                return {'Images': []}
            if (service, action) == ('autoscaling', 'describe-auto-scaling-groups'):
                return {'AutoScalingGroups': []}
            if (service, action) == ('ec2', 'describe-launch-templates'):
                return {'LaunchTemplates': []}
            if (service, action) == ('ec2', 'describe-fleets'):
                return {'Fleets': []}
            if (service, action) == ('ec2', 'describe-spot-fleet-requests'):
                return {'SpotFleetRequestConfigs': []}
            if (service, action) == ('ec2', 'describe-instances'):
                return {'Reservations': []}
            if (service, action) == ('imagebuilder', 'list-images'):
                return {'imageVersionList': []}
            if (service, action) == ('ec2', 'describe-snapshots'):
                return {'Snapshots': []}
            if (service, action) == ('s3api', 'get-bucket-versioning'):
                return {'Status': 'Enabled'}
            if (service, action) == ('s3api', 'list-object-versions'):
                if '--key-marker' in args:
                    return {'Versions': [dict(old_object, VersionId='version-2')],
                            'DeleteMarkers': [], 'IsTruncated': False}
                return {'Versions': [], 'DeleteMarkers': [], 'IsTruncated': True,
                        'NextKeyMarker': old_object['Key'], 'NextVersionIdMarker': 'version-1'}
            return {}

        with patch.object(release, 'aws', aws):
            release.clean_runner_resources('runner', {'windows': {}}, None, ACCOUNT, REGION)

        deleted = [call for call in calls if call[1] == 'delete-object']
        self.assertEqual(len(deleted), 1)
        self.assertEqual(deleted[0][2][-2:], ('--version-id', 'version-2'))

    def test_cleanup_keeps_outputs_from_old_running_image_builder_builds(self):
        now = datetime.now(timezone.utc)
        image = {
            'ImageId': 'ami-' + '4' * 17,
            'State': 'available',
            'CreationDate': (now - timedelta(days=120)).isoformat().replace('+00:00', 'Z'),
            'BlockDeviceMappings': [],
            'Tags': [
                {'Key': 'MoonHubRelease', 'Value': '4' * 40},
                {'Key': 'MoonHubRunnerPool', 'Value': 'windows'},
                {'Key': 'MoonHubRuntimeSHA256', 'Value': '4' * 64},
            ],
        }
        recent_images = [dict(image, ImageId=f'ami-{number:017x}',
                              CreationDate=(now - timedelta(days=number)).isoformat().replace('+00:00', 'Z'),
                              Tags=[dict(tag) for tag in image['Tags']])
                         for number in (5, 6)]
        resource = 'moonhub-windows-' + 'a' * 20
        image_arn = f'arn:aws:imagebuilder:{REGION}:{ACCOUNT}:image/{resource}/1.0.0'
        build_arn = image_arn + '/1'
        calls = []

        def aws(service, action, *args, **kwargs):
            calls.append((service, action, args, kwargs))
            if (service, action) == ('ec2', 'describe-images'):
                return {'Images': [image, *recent_images]}
            if (service, action) == ('autoscaling', 'describe-auto-scaling-groups'):
                return {'AutoScalingGroups': []}
            if (service, action) == ('ec2', 'describe-launch-templates'):
                return {'LaunchTemplates': []}
            if (service, action) == ('ec2', 'describe-fleets'):
                return {'Fleets': []}
            if (service, action) == ('ec2', 'describe-spot-fleet-requests'):
                return {'SpotFleetRequestConfigs': []}
            if (service, action) == ('ec2', 'describe-instances'):
                return {'Reservations': []}
            if (service, action) == ('imagebuilder', 'list-images'):
                return {'imageVersionList': [{'name': resource, 'arn': image_arn}]}
            if (service, action) == ('imagebuilder', 'list-image-build-versions'):
                return {'imageSummaryList': [{'arn': build_arn}]}
            if (service, action) == ('imagebuilder', 'get-image'):
                return {'image': {
                    'dateCreated': (now - timedelta(days=120)).isoformat().replace('+00:00', 'Z'),
                    'state': {'status': 'BUILDING'},
                    'tags': {'MoonHubRelease': '5' * 40},
                    'outputResources': {'amis': [{'region': REGION, 'accountId': ACCOUNT, 'image': image['ImageId']}]}},
                }
            if (service, action) == ('ec2', 'describe-snapshots'):
                return {'Snapshots': []}
            if (service, action) == ('s3api', 'get-bucket-versioning'):
                return {}
            if (service, action) == ('s3api', 'list-objects-v2'):
                return {'Contents': []}
            if (service, action) == ('s3api', 'delete-object'):
                self.fail('The canceled Image Builder build still pins its S3 release revision')
            return {}

        with patch.object(release, 'aws', aws):
            release.clean_runner_resources('runner', {'windows': {}}, None, ACCOUNT, REGION)

        self.assertTrue(any(action == 'cancel-image-creation' for _, action, _, _ in calls))
        self.assertFalse(any(action == 'deregister-image' for _, action, _, _ in calls))

    def test_cleanup_build_output_with_shared_snapshot_preserves_unmanaged_reference(self):
        now = datetime.now(timezone.utc)
        shared_snapshot = 'snap-' + 'a' * 17
        image = {
            'ImageId': 'ami-' + '4' * 17,
            'State': 'available',
            'CreationDate': (now - timedelta(days=120)).isoformat().replace('+00:00', 'Z'),
            'BlockDeviceMappings': [{'DeviceName': '/dev/sda1', 'Ebs': {'SnapshotId': shared_snapshot}}],
            'Tags': [
                {'Key': 'MoonHubRelease', 'Value': '4' * 40},
                {'Key': 'MoonHubRunnerPool', 'Value': 'windows'},
                {'Key': 'MoonHubRuntimeSHA256', 'Value': '4' * 64},
            ],
        }
        recent_images = [dict(image, ImageId=f'ami-{number:017x}',
                              CreationDate=(now - timedelta(days=number)).isoformat().replace('+00:00', 'Z'),
                              BlockDeviceMappings=[], Tags=[dict(tag) for tag in image['Tags']])
                         for number in (5, 6)]
        unmanaged = {'ImageId': 'ami-' + 'f' * 17,
                     'BlockDeviceMappings': [{'DeviceName': '/dev/sda1', 'Ebs': {'SnapshotId': shared_snapshot}}]}
        resource = 'moonhub-windows-' + 'a' * 20
        image_arn = f'arn:aws:imagebuilder:{REGION}:{ACCOUNT}:image/{resource}/1.0.0'
        build_arn = image_arn + '/1'
        build_deleted = False
        calls = []

        def aws(service, action, *args, **kwargs):
            nonlocal build_deleted
            calls.append((service, action, args, kwargs))
            if (service, action) == ('ec2', 'describe-images'):
                return {'Images': [image, *recent_images, unmanaged]}
            if (service, action) == ('autoscaling', 'describe-auto-scaling-groups'):
                return {'AutoScalingGroups': []}
            if (service, action) == ('ec2', 'describe-launch-templates'):
                return {'LaunchTemplates': []}
            if (service, action) == ('ec2', 'describe-fleets'):
                return {'Fleets': []}
            if (service, action) == ('ec2', 'describe-spot-fleet-requests'):
                return {'SpotFleetRequestConfigs': []}
            if (service, action) == ('ec2', 'describe-instances'):
                return {'Reservations': []}
            if (service, action) == ('imagebuilder', 'list-images'):
                return {'imageVersionList': [{'name': resource, 'arn': image_arn}]}
            if (service, action) == ('imagebuilder', 'list-image-build-versions'):
                return {'imageSummaryList': [] if build_deleted else [{'arn': build_arn}]}
            if (service, action) == ('imagebuilder', 'get-image'):
                return {'image': {
                    'dateCreated': (now - timedelta(days=120)).isoformat().replace('+00:00', 'Z'),
                    'state': {'status': 'AVAILABLE'},
                    'outputResources': {'amis': [{'region': REGION, 'accountId': ACCOUNT, 'image': image['ImageId']}]}},
                }
            if (service, action) == ('imagebuilder', 'delete-image'):
                build_deleted = True
                return {}
            if (service, action) == ('ec2', 'deregister-image'):
                return {'DeleteSnapshotResults': [{'SnapshotId': shared_snapshot, 'ReturnCode': 'skipped'}]}
            if (service, action) == ('ec2', 'describe-snapshots'):
                return {'Snapshots': []}
            if (service, action) == ('s3api', 'get-bucket-versioning'):
                return {'Status': ''}
            if (service, action) == ('s3api', 'list-objects-v2'):
                return {'Contents': []}
            if (service, action) == ('s3api', 'list-object-versions'):
                return {'Versions': [], 'DeleteMarkers': []}
            return {}

        with patch.object(release, 'aws', aws):
            release.clean_runner_resources('runner', {'windows': {}}, None, ACCOUNT, REGION)

        deregistrations = [call for call in calls if call[1] == 'deregister-image']
        self.assertEqual(len(deregistrations), 1)
        self.assertIn('--delete-associated-snapshots', deregistrations[0][2])
        self.assertFalse(any(call[1] == 'create-tags' for call in calls))


class RolloutTest(unittest.TestCase):
    def test_canary_requires_native_account_credential(self):
        with tempfile.TemporaryDirectory() as directory, patch.dict(production.os.environ, MOONHUB_SERVER='https://moonhub.example'):
            token = Path(directory) / 'token'
            settings = dict(repository='operations/checkout', branch='release', workflow='.github/workflows/checkout.yml',
                            commit=REVISION, token_file=str(token))
            token.write_text('repository-bound-token')
            token.chmod(0o600)
            with self.assertRaisesRegex(ValueError, 'account token'):
                production.Canary(settings)
            token.write_text('mh_' + MANIFEST)
            self.assertEqual(production.Canary(settings).commit, REVISION)

    def test_rollout_canaries_and_recovery(self):
        for outcome in ('success', 'failure', 'interrupted', 'rollback interrupted'):
            with self.subTest(outcome=outcome), tempfile.TemporaryDirectory() as directory:
                self.exercise(Path(directory), outcome)

    def exercise(self, path, outcome):
        pools = {
            'linux': {'id': '1', 'name': 'linux', 'group': 'release-linux', 'job': 'linux', 'ami': 'ami-' + '1' * 17},
            'windows': {'id': '2', 'name': 'windows', 'group': 'release-windows', 'job': 'windows', 'ami': 'ami-' + '2' * 17},
        }
        dind = dict(id='3', name='debian', group='release-dind', job='debian', image='runner@sha256:' + MANIFEST)
        configs = {
            '1': {'execution_mode': 'linux-ci', 'template_version': '6', 'runner_image': 'linux:previous'},
            '2': {'execution_mode': 'windows-vm', 'template_version': '6'},
        }
        providers = {pool['id']: dict(id=pool['id'], name=name, mode='asg', config=configs[pool['id']],
                                     paused=0, revision='21', applied=True) for name, pool in pools.items()}
        policy = path / 'policy.json'
        production.save(policy, {'provider': {'id': '3'}, 'environments': [{'name': 'debian'}]})
        settings = dict(canary={'repository': 'operations/checkout'}, dind={'debian': dind}, pools=pools)
        manifest = dict(revision=REVISION, pools={'linux': {'platform': 'Linux'}, 'windows': {'platform': 'Windows'}})
        operations, attempted = [], []
        failure = outcome in ('failure', 'rollback interrupted')
        pending = path / 'pending.json'
        receipt = path / f'{REVISION}-{MANIFEST}-{production.digest(production.canonical(settings))}.json'
        dind_manifest = path / 'dind-release.json'
        production.save(dind_manifest, {'source_sha': REVISION, 'variants': []})
        self_check = self

        def state(operation, **request):
            operations.append(operation)
            if operation == 'state':
                return [dict(providers[entry['id']]) for entry in request['providers']]
            if operation == 'release-targets':
                self.assertEqual({target['id'] for target in request['providers']}, {'1', '2'})
                self.assertEqual({target['id'] for target in request['targets']}, {'1', '2', '3'})
                return True
            for snapshot in request['providers']:
                provider = providers[snapshot['id']]
                self.assertEqual(snapshot['revision'], provider['revision'])
                self.assertEqual(snapshot['paused'], provider['paused'])
                if operation == 'change':
                    self.assertEqual(provider['paused'], 1)
                    provider.update(config=snapshot['changes'], revision=str(int(provider['revision']) + 1))
                else:
                    provider['paused'] = int(operation == 'pause')
            return True

        class Canary:
            def __init__(self, settings):
                pass

            def check_branch(self):
                pass

            def request(self, suffix):
                self_check.assertEqual(suffix, '/runs')
                return {'items': []}

            def dispatch(self, target):
                for provider in providers.values():
                    self_check.assertEqual(provider['config']['template_version'], '7')
                    self_check.assertEqual(provider['paused'], 0)
                attempted.append(target['name'])
                return str(10 + len(attempted))

            def verify(self, target, number):
                if failure and target['name'] == 'windows':
                    raise RuntimeError('Windows checkout failed')
                return {'run': number}

            def cancel_many(self, numbers):
                operations.extend('cancel' for number in numbers)

        with patch.object(production, 'configure_targets', return_value=pools), \
             patch.object(production, 'Canary', Canary), patch.object(production, 'state', state), \
             patch.object(production, 'dind_targets', return_value=[dind]), \
             patch.object(production, 'verify_ami', return_value=('/dev/sda1', 40)), \
             patch.object(production, 'stage_template', return_value='7'), \
             patch.object(production, 'group_ready', return_value=True), \
             patch.object(production, 'drain'), patch.dict(production.os.environ, MOONHUB_DIND_ENVIRONMENTS_FILE=str(policy)):
            production.prepare(settings, manifest, MANIFEST, path, dind_manifest)
            for provider in providers.values():
                provider['paused'] = 1
            if outcome == 'interrupted':
                saved = json.loads(pending.read_bytes())
                saved['runs'] = ['9']
                production.save(pending, saved)
                for row in saved['after']:
                    providers[row['id']].update(config=row['config'], revision=row['revision'], paused=0)
                production.prepare(settings, manifest, MANIFEST, path, dind_manifest)
            if outcome == 'rollback interrupted':
                with patch.object(production, 'restore', side_effect=RuntimeError('interrupted')), \
                     self.assertRaisesRegex(RuntimeError, 'Windows checkout failed.*interrupted'):
                    production.rollout(settings, manifest, MANIFEST, path, dind_manifest)
                self.assertTrue(json.loads(pending.read_bytes())['rollback'])
                self.assertFalse(receipt.exists())
                production.prepare(settings, manifest, MANIFEST, path, dind_manifest)
                self.assertNotIn('rollback', json.loads(pending.read_bytes()))
                failure = False
                attempted.clear()
            if failure:
                with self.assertRaisesRegex(RuntimeError, 'Windows checkout failed'):
                    production.rollout(settings, manifest, MANIFEST, path, dind_manifest)
                for provider in providers.values():
                    self.assertEqual(provider['config'], configs[provider['id']])
                    self.assertEqual(provider['paused'], 0)
                    self.assertEqual(provider['revision'], '23')
                self.assertIn('cancel', operations)
                self.assertFalse(pending.exists())
                self.assertFalse(receipt.exists())
            else:
                production.rollout(settings, manifest, MANIFEST, path, dind_manifest)
                self.assertTrue(receipt.exists())
                self.assertEqual(providers['1']['config']['runner_image'], 'moonhub-linux-ci:release-' + REVISION)
                self.assertEqual([row['paused'] for row in providers.values()], [0, 0])
                if outcome == 'interrupted':
                    self.assertIn('cancel', operations)
                    self.assertTrue(all(row['revision'] == '22' for row in providers.values()))
                operations.clear()
                production.prepare(settings, manifest, MANIFEST, path, dind_manifest)
                production.rollout(settings, manifest, MANIFEST, path, dind_manifest)
                self.assertEqual(set(operations), {'state', 'release-targets'})
            self.assertEqual(attempted, ['linux', 'windows', 'debian'])
            if outcome == 'success':
                production.save(dind_manifest, {'source_sha': REVISION, 'variants': [], 'image_set': '42-2'})
                with self.assertRaisesRegex(RuntimeError, 'changed since checkout verification'):
                    production.rollout(settings, manifest, MANIFEST, path)
                self.assertFalse(pending.exists())
                self.assertTrue(receipt.exists())
                self.assertEqual(len(attempted), 3)
                production.prepare(settings, manifest, MANIFEST, path, dind_manifest)
                self.assertFalse(receipt.exists())
                self.assertTrue(pending.exists())
                production.rollout(settings, manifest, MANIFEST, path)
                self.assertFalse(pending.exists())
                self.assertTrue(receipt.exists())
                self.assertEqual(attempted, ['linux', 'windows', 'debian'] * 2)

    def test_unacknowledged_asg_still_has_to_drain(self):
        row = dict(id='1', mode='asg', name='linux', config={'template_version': '7'}, revision='22', paused=1,
                   applied=False, active=0)
        pool = dict(name='linux')
        with patch.object(production, 'state', return_value=[row]), \
             patch.object(production, 'group_ready', side_effect=[False, True]) as group_ready, \
             patch.object(production.time, 'sleep'):
            production.drain({'linux': pool}, [row])
        self.assertEqual(group_ready.call_count, 2)
        group_ready.assert_called_with(pool, None, empty=True)

    def test_recovery_leaves_an_untouched_asg_running(self):
        row = dict(id='1', mode='asg', name='linux', config={'template_version': '6'}, revision='21', paused=0,
                   applied=True, active=1)
        candidate = dict(row, config={'template_version': '7'}, revision='22')
        with tempfile.TemporaryDirectory() as directory, patch.object(production, 'state', return_value=[row]) as state:
            journal = Path(directory) / 'pending.json'
            saved = dict(before=[row], after=[candidate])
            production.save(journal, saved)
            production.restore(saved, {}, journal)
            state.assert_called_once_with('state', providers=[row])
            self.assertTrue(journal.exists(), 'keep recovery state until all receipts have been removed')

    def test_canary_rejects_wrong_worker_image_or_provider(self):
        canary = object.__new__(production.Canary)
        canary.repository = 'operations/checkout'
        canary.commit = REVISION
        canary.request = lambda _: {'run': {'status': 'completed', 'conclusion': 'success', 'commit_sha': REVISION}}
        ami = 'ami-' + '1' * 17
        target = dict(name='linux', id='1', job='checkout', ami=ami)
        attempt = dict(provider='1', worker='i-' + '1' * 17, actual='success', checked_out=True, environment=None)
        describe = {'Reservations': [{'Instances': [{'ImageId': ami}]}]}
        with patch.object(production, 'state', return_value=attempt), patch.object(production, 'aws', return_value=describe):
            self.assertEqual(canary.verify(target, '1')['worker'], attempt['worker'])
            attempt['checked_out'] = False
            with self.assertRaisesRegex(RuntimeError, 'did not complete checkout and HEAD verification'):
                canary.verify(target, '1')
            attempt['checked_out'] = True
            attempt['provider'] = '9'
            with self.assertRaisesRegex(RuntimeError, 'did not succeed on linux'):
                canary.verify(target, '1')
            attempt['provider'] = '1'
            describe['Reservations'][0]['Instances'][0]['ImageId'] = 'ami-' + '9' * 17
            with self.assertRaisesRegex(RuntimeError, 'wrong AMI'):
                canary.verify(target, '1')
            with self.assertRaisesRegex(RuntimeError, 'wrong DinD digest'):
                canary.verify(dict(name='debian', id='1', job='checkout', image='runner@sha256:' + MANIFEST), '1')

    def test_launch_template_restates_snapshot_mappings(self):
        ami = 'ami-' + '1' * 17
        original = dict(ImageId='ami-' + '0' * 17, BlockDeviceMappings=[
            {'DeviceName': '/dev/sda1', 'Ebs': {'Encrypted': True, 'DeleteOnTermination': True, 'VolumeSize': 50}},
            {'DeviceName': '/dev/sdf', 'Ebs': {'Encrypted': True, 'DeleteOnTermination': True, 'SnapshotId': 'snap-123'}},
        ])
        pool = dict(name='linux', template='lt-' + '0' * 17, root=('/dev/sda1', 40))

        def aws(service, action, *args, **kwargs):
            if action == 'describe-launch-template-versions':
                return {'LaunchTemplateVersions': []}
            self.assertEqual(kwargs['request']['LaunchTemplateData'], dict(ImageId=ami, BlockDeviceMappings=original['BlockDeviceMappings']))
            return {'LaunchTemplateVersion': dict(VersionNumber=7, LaunchTemplateData=dict(original, ImageId=ami))}

        with patch.object(production, 'template', return_value=original), patch.object(production, 'aws', aws):
            self.assertEqual(production.stage_template(pool, '6', ami, REVISION), '7')
            original['BlockDeviceMappings'][0]['Ebs']['SnapshotId'] = 'snap-old-root'
            with self.assertRaisesRegex(RuntimeError, 'cannot boot the new AMI root'):
                production.stage_template(pool, '6', ami, REVISION)

    def test_db_resume_requires_controller_acknowledgement_in_same_transaction(self):
        script = """
          const { spawnSync } = require('node:child_process');
          const fs = require('node:fs');
          const { createTestDatabase, PostgresFixture } = require('./scripts/fixtures/postgres.cjs');
          const config = createTestDatabase();
          const db = new PostgresFixture(config);
          const assert = require('node:assert/strict');
          const input = fs.readFileSync('./deploy/production-runner-state.cjs');
          async function runnerState(request) {
            const result = spawnSync(process.execPath, ['--no-warnings', '-', JSON.stringify(request)],
              { input, encoding: 'utf8', env: { ...process.env, MOONHUB_POSTGRES_CONFIG: config } });
            if (result.status !== 0) throw new Error(result.stderr || String(result.error));
            return JSON.parse(result.stdout);
          }
          db.exec(`CREATE TABLE pipeline_provider(id BIGINT PRIMARY KEY, name TEXT, mode TEXT, paused BIGINT,
            config_json TEXT, config_revision INTEGER, observed_revision INTEGER, applied_revision INTEGER,
            control_status TEXT, controller_until_ms BIGINT, revoked BIGINT, repository_scope TEXT);
            INSERT INTO pipeline_provider VALUES (1,'linux','asg',1,'{}',6,6,5,'pending',${Date.now() + 60000},0,'all');
            INSERT INTO pipeline_provider VALUES (2,'windows','asg',0,'{"execution_mode":"windows-vm"}',1,1,1,'applied',0,0,'all');
            INSERT INTO pipeline_provider VALUES (3,'macos','asg',0,'{"execution_mode":"macos-vm"}',1,1,1,'applied',0,0,'all');
            CREATE TABLE pipeline_provider_repository(provider_id INTEGER, repository_id INTEGER);
            CREATE TABLE team(id INTEGER, name_key TEXT);
            INSERT INTO team VALUES (1,'ops');
            CREATE TABLE repository(id INTEGER, team_id INTEGER, name TEXT, ready INTEGER);
            INSERT INTO repository VALUES (1,1,'checkout',1);
            CREATE TABLE pipeline_runner_group(id INTEGER, name TEXT);
            INSERT INTO pipeline_runner_group VALUES (1,'linux');
            CREATE TABLE pipeline_runner_group_repository(group_id INTEGER, repository_id INTEGER);
            INSERT INTO pipeline_runner_group_repository VALUES (1,1);
            CREATE TABLE pipeline_runner_group_provider(group_id INTEGER, provider_id INTEGER);
            INSERT INTO pipeline_runner_group_provider VALUES (1,1);
            CREATE TABLE pipeline_run(id INTEGER, repository_id INTEGER, number INTEGER, commit_sha TEXT);
            INSERT INTO pipeline_run VALUES (1,1,10,'${'a'.repeat(40)}');
            CREATE TABLE pipeline_job(id INTEGER, run_id INTEGER, job_key TEXT);
            INSERT INTO pipeline_job VALUES (1,1,'linux');
            CREATE TABLE pipeline_job_attempt(id INTEGER, job_id INTEGER, provider_id INTEGER, conclusion TEXT, worker_id INTEGER);
            INSERT INTO pipeline_job_attempt VALUES (1,1,1,'success',1);
            CREATE TABLE pipeline_worker(id INTEGER, worker_key TEXT);
            INSERT INTO pipeline_worker VALUES (1,'i-aaaaaaaaaaaaaaaaa');
            CREATE TABLE pipeline_job_environment(job_id INTEGER, environment_json TEXT);
            CREATE TABLE pipeline_step(attempt_id INTEGER, step_id TEXT, state TEXT);
            INSERT INTO pipeline_step VALUES (1,'checkout','success'),(1,'verify-head','skipped');`);
          (async () => {
            const providers = [{id:'1',name:'linux',revision:'6',paused:1,config:{}}];
            const resume = {operation:'resume',providers};
            await assert.rejects(runnerState(resume), /configuration changed/);
            assert.equal(db.prepare('SELECT paused FROM pipeline_provider').get().paused, 1);
            db.exec("UPDATE pipeline_provider SET applied_revision=6,control_status='applied'");
            await runnerState(resume);
            assert.equal(db.prepare('SELECT paused FROM pipeline_provider').get().paused, 0);
            const targets = {operation:'release-targets', owner:'ops', repo:'checkout', providers, targets:[{id:'1',group:'linux'}]};
            await assert.rejects(runnerState(targets), /missing from the release policy: windows/);
            targets.providers.push({id:'2'});
            await runnerState(targets);
            db.exec("UPDATE pipeline_provider SET repository_scope='selected' WHERE id=1");
            await assert.rejects(runnerState(targets), /cannot accept the canary repository/);
            db.exec('INSERT INTO pipeline_provider_repository VALUES (1,1)');
            await runnerState(targets);
            db.exec('INSERT INTO pipeline_runner_group_provider VALUES (1,2)');
            await assert.rejects(runnerState(targets), /exactly provider 1/);
            db.exec('DELETE FROM pipeline_runner_group_provider WHERE provider_id=2; DELETE FROM pipeline_runner_group_repository');
            await assert.rejects(runnerState(targets), /canary repository access/);
            const attempt = {operation:'attempt', owner:'ops', repo:'checkout', number:'10', job:'linux', commit:'a'.repeat(40)};
            assert.equal((await runnerState(attempt)).checked_out, false);
            db.exec("UPDATE pipeline_step SET state='success' WHERE step_id='verify-head'");
            assert.equal((await runnerState(attempt)).checked_out, true);
            await assert.rejects(runnerState({...attempt, commit:'b'.repeat(40)}), /exactly one canary attempt/);
          })().catch(error => { console.error(error); process.exitCode = 1; }).finally(() => db.close());
        """
        result = subprocess.run(['node', '--no-warnings', '-e', script], cwd=production.ROOT.parent,
                                capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == '__main__':
    unittest.main()
