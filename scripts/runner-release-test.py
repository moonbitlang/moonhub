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
import runner_release_cleanup as cleanup


REVISION = 'a' * 40
MANIFEST = 'b' * 64
ACCOUNT = '123456789012'
REGION = 'us-west-2'
LINUX = {'platform': 'Linux', 'base_ami': 'ami-' + '0' * 17,
         'template': 'lt-' + '0' * 17,
         'infrastructure': f'arn:aws:imagebuilder:{REGION}:{ACCOUNT}:infrastructure-configuration/linux',
         'base_task_image': f'{ACCOUNT}.dkr.ecr.{REGION}.amazonaws.com/moonhub-release/runner-base:base',
         'base_task_id': 'sha256:' + '0' * 64,
         'disk_gib': 40, 'root_device': '/dev/sda1', 'selector': 'ubuntu-22.04'}
WINDOWS = {'platform': 'Windows', 'base_ami': 'ami-' + '1' * 17,
           'template': 'lt-' + '1' * 17,
           'disk_gib': 120,
           'infrastructure': f'arn:aws:imagebuilder:{REGION}:{ACCOUNT}:infrastructure-configuration/windows'}


class ImageBuilderTest(unittest.TestCase):
    def test_build_policy_requires_a_template_for_every_platform(self):
        for source in (LINUX, WINDOWS):
            with self.subTest(platform=source['platform']):
                invalid = dict(source)
                del invalid['template']
                pools = {'linux': LINUX, 'windows': WINDOWS}
                pools['linux' if source['platform'] == 'Linux' else 'windows'] = invalid
                with self.assertRaisesRegex(KeyError, 'template'):
                    release.build_policy(dict(bucket='runner', pools=pools), ACCOUNT, REGION)

    def test_build_policy_rejects_shared_launch_templates_between_pools(self):
        shared = dict(WINDOWS, template=LINUX['template'])
        with self.assertRaisesRegex(ValueError, 'Each runner pool needs its own launch template'):
            release.build_policy(
                dict(bucket='runner', pools={'linux': LINUX, 'windows': shared}),
                ACCOUNT,
                REGION,
            )

    def test_ami_publication_stages_every_template_before_setting_defaults(self):
        names = ['linux', 'windows']
        pools = {'linux': LINUX, 'windows': WINDOWS}
        build_pools = pools
        manifest = {'pools': {
            name: {'ami': 'ami-' + str(index) * 17, 'platform': pools[name]['platform'],
                   'bundle_sha256': str(index) * 64}
            for index, name in enumerate(names, 2)
        }}
        defaults = {name: '4' for name in names}
        calls = []

        def aws(service, action, *args, **kwargs):
            calls.append((action, args, kwargs))
            if action == 'describe-images':
                image = args[args.index('--image-ids') + 1]
                if image not in {value['ami'] for value in manifest['pools'].values()}:
                    name = next(key for key, pool in pools.items()
                                if pool['base_ami'] == image)
                    mappings = [{'DeviceName': '/dev/sda1', 'Ebs': {'VolumeSize': 40}}]
                    return {'Images': [{'ImageId': image, 'RootDeviceName': '/dev/sda1',
                                        'BlockDeviceMappings': mappings}]}
                name = next(key for key, value in manifest['pools'].items() if value['ami'] == image)
                index = names.index(name) + 2
                windows = pools[name]['platform'] == 'Windows'
                return {'Images': [{'ImageId': image, 'State': 'available', 'Public': False,
                                    'Architecture': 'x86_64', 'RootDeviceName': '/dev/sda1',
                                    'Platform': 'windows' if windows else None,
                                    'BlockDeviceMappings': [{'DeviceName': '/dev/sda1',
                                                             'Ebs': {'Encrypted': True, 'VolumeSize': 40}}],
                                    'Tags': [{'Key': 'MoonHubRunnerPool', 'Value': name},
                                             {'Key': 'MoonHubRelease', 'Value': REVISION},
                                             {'Key': 'MoonHubRuntimeSHA256', 'Value': str(index) * 64}]}]}
            if action == 'describe-launch-templates':
                template = args[args.index('--launch-template-ids') + 1]
                name = next(key for key, pool in pools.items() if pool['template'] == template)
                return {'LaunchTemplates': [{'LaunchTemplateId': template,
                                             'DefaultVersionNumber': int(defaults[name])}]}
            if action == 'describe-launch-template-versions':
                template = args[args.index('--launch-template-id') + 1]
                if '--filters' in args:
                    return {'LaunchTemplateVersions': []}
                version = args[args.index('--versions') + 1]
                name = next(key for key, pool in pools.items() if pool['template'] == template)
                image = manifest['pools'][name]['ami'] if version == '5' else 'ami-' + ('0' if name == 'linux' else '1') * 17
                return {'LaunchTemplateVersions': [{'VersionNumber': int(version),
                                                    'LaunchTemplateData': {'ImageId': image,
                                                                           'InstanceType': 'm6a.large',
                                                                           'MetadataOptions': {'HttpTokens': 'required'}}}]}
            if action == 'create-launch-template-version':
                request = kwargs['request']
                template = request['LaunchTemplateId']
                name = next(key for key, pool in pools.items() if pool['template'] == template)
                image = manifest['pools'][name]['ami']
                return {'LaunchTemplateVersion': {'VersionNumber': 5,
                                                  'LaunchTemplateData': {'ImageId': image,
                                                                         'InstanceType': 'm6a.large',
                                                                         'MetadataOptions': {'HttpTokens': 'required'}}}}
            if action == 'modify-launch-template':
                request = kwargs['request']
                name = next(key for key, pool in pools.items() if pool['template'] == request['LaunchTemplateId'])
                defaults[name] = request['DefaultVersion']
                return {}
            self.fail(f'Unexpected AWS call {action} {args}')

        with patch.object(release, 'aws', aws):
            staged = release.publish_ami_versions(manifest, MANIFEST, pools, build_pools, REVISION)
        self.assertEqual({name: row['version'] for name, row in staged.items()}, {'linux': '5', 'windows': '5'})
        operations = [call[0] for call in calls]
        last_stage = max(index for index, operation in enumerate(operations)
                         if operation == 'create-launch-template-version')
        first_default = operations.index('modify-launch-template')
        self.assertLess(last_stage, first_default)
        self.assertEqual(defaults, {'linux': '5', 'windows': '5'})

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

    def test_linux_vm_policy_installs_and_probes_the_guest_without_a_task_image(self):
        pool = {key: value for key, value in LINUX.items() if not key.startswith('base_task_')}
        pool['execution'] = 'vm'
        policy = dict(bucket='runner', pools={'linux': pool, 'windows': WINDOWS})
        release.build_policy(policy, ACCOUNT, REGION)
        document = release.component(pool, REVISION, 's3://runner/bundle', MANIFEST, REGION)
        commands = json.dumps(document)
        self.assertIn(MANIFEST, commands)
        self.assertIn('base64 -d | bash -s -- /var/tmp/moonhub-release-runtime.tar ubuntu-22.04', commands)
        self.assertIn('moonhub-ci-host probe', commands)
        self.assertIn('sudo -n true', commands)
        for legacy in ('docker pull', '--privileged', '/var/lib/docker'):
            self.assertNotIn(legacy, commands)
        for key in ('base_task_image', 'base_task_id'):
            bad_pool = dict(pool, **{key: LINUX[key]})
            with self.assertRaisesRegex(ValueError, 'cannot specify a base task image'):
                release.build_policy(dict(bucket='runner', pools={'linux': bad_pool, 'windows': WINDOWS}), ACCOUNT, REGION)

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
                self.assertIn('moonhub-linux-ci:current --linux-ci --probe-environment', task_probe)
                self.assertNotIn('--entrypoint', task_probe)
                xxd_probe = next(command for command in test['steps'][0]['inputs']['commands']
                                 if 'xxd -r -p' in command)
                self.assertIn('--user 10001:10001 --entrypoint bash moonhub-linux-ci:current', xxd_probe)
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

    def test_platform_build_pins_selected_pools_and_retry_reuses_manifest(self):
        for platform in ('linux', 'windows'):
            with self.subTest(platform=platform), tempfile.TemporaryDirectory() as directory:
                self.exercise_platform_build(platform, Path(directory))

    def exercise_platform_build(self, platform, path):
        pools = dict(linux=LINUX, openseek=dict(LINUX, template='lt-' + '2' * 17), windows=WINDOWS)
        selected = {name for name, pool in pools.items() if pool['platform'].lower() == platform}
        policy = dict(bucket='runner', pools=pools)
        objects = {}
        builds = []

        def aws(service, action, *args):
            if (service, action) == ('sts', 'get-caller-identity'):
                return {'Account': ACCOUNT}
            self.assertEqual((service, action), ('s3api', 'list-objects-v2'))
            return {'Contents': [{'Key': key} for key in sorted(objects)]}

        def prepare(name, pool, *_):
            self.assertEqual(pool['platform'].lower(), platform)
            builds.append(name)
            return dict(ami='ami-' + 'a' * 17, base_ami=pool['base_ami'])

        def put(bucket, key, source, expected):
            self.assertEqual(expected, release.checksum(source))
            objects[key] = source.read_bytes()

        bundle = path / ('ubuntu-22.04.tar' if platform == 'linux' else 'runner.zip')
        bundle.write_bytes(b'tested runtime')
        artifact_args = (['--linux', str(path)] if platform == 'linux' else
                         ['--windows', str(bundle), '--checksum', release.checksum(bundle)])
        output = path / 'output'
        summary = path / 'summary'
        env = dict(GITHUB_SHA=REVISION, AWS_REGION=REGION, RUNNER_RELEASE_POLICY=json.dumps(policy),
                   GITHUB_OUTPUT=str(output), GITHUB_STEP_SUMMARY=str(summary), GITHUB_RUN_ID='10', GITHUB_RUN_ATTEMPT='1')
        full = dict(format=1, revision=REVISION, policy_sha256=release.digest(release.canonical(policy)), pools=pools)
        full_bytes = release.canonical(full)
        objects[release.manifest_path(REVISION, release.digest(full_bytes))] = full_bytes
        find_args = ['runner_release.py', 'find', '--platforms', platform]
        with patch.dict(release.os.environ, env), patch.object(release, 'aws', aws), \
             patch.object(release, 'get_object', side_effect=lambda bucket, key, target: target.write_bytes(objects[key])), \
             patch.object(release, 'put_object', side_effect=put), patch.object(release, 'prepare_image', side_effect=prepare):
            with patch.object(sys, 'argv', find_args):
                release.main()
            self.assertFalse(output.exists())
            with patch.object(sys, 'argv', ['runner_release.py', 'build', '--platforms', platform, *artifact_args]):
                release.main()
            checksum = output.read_text().strip().removeprefix('manifest=')
            saved = json.loads(objects[release.manifest_path(REVISION, checksum)])
            self.assertEqual(saved['format'], 2)
            self.assertEqual(saved['retained_pools'], sorted(pools.keys() - selected))
            self.assertEqual(set(saved['pools']), selected)
            self.assertEqual(sum(key.endswith(bundle.suffix) for key in objects), 1)
            for name in saved['retained_pools']:
                self.assertIn(f'`{name}` retains its currently applied AMI', summary.read_text())
            with patch.object(sys, 'argv', find_args):
                release.main()
            self.assertEqual(output.read_text().splitlines(), [f'manifest={checksum}'] * 2)
        self.assertCountEqual(builds, selected)

    def test_partial_manifest_must_account_for_every_pool_once(self):
        pools = dict(linux=LINUX, windows=WINDOWS)
        manifest = dict(format=2, pools={'linux': {}}, retained_pools=['windows'])
        self.assertTrue(release.manifest_pool_set_matches(manifest, pools))
        for retained in ([], ['linux'], ['windows', 'windows'], ['other'], [{}]):
            self.assertFalse(release.manifest_pool_set_matches(dict(manifest, retained_pools=retained), pools))
        self.assertFalse(release.manifest_pool_set_matches(dict(manifest, format=1), pools))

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

        manifest = dict(format=2, revision='a' * 40, retained_pools=['linux'],
                        pools={'windows': {'ami': image_rows[2]['ImageId']}})
        with patch.object(cleanup, 'aws', aws):
            cleanup.clean_runner_resources('runner', {'windows': {}, 'linux': {}}, manifest, ACCOUNT, REGION)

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

        with patch.object(cleanup, 'aws', aws):
            cleanup.clean_runner_resources('runner', {'windows': {}}, None, ACCOUNT, REGION)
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

        with patch.object(cleanup, 'aws', aws):
            cleanup.clean_runner_resources('runner', {'windows': {}}, None, ACCOUNT, REGION)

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

        with patch.object(cleanup, 'aws', aws):
            cleanup.clean_runner_resources('runner', {'windows': {}}, None, ACCOUNT, REGION)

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

        with patch.object(cleanup, 'aws', aws):
            cleanup.clean_runner_resources('runner', {'windows': {}}, None, ACCOUNT, REGION)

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

        with patch.object(cleanup, 'aws', aws):
            cleanup.clean_runner_resources('runner', {'windows': {}}, None, ACCOUNT, REGION)

        deregistrations = [call for call in calls if call[1] == 'deregister-image']
        self.assertEqual(len(deregistrations), 1)
        self.assertIn('--delete-associated-snapshots', deregistrations[0][2])
        self.assertFalse(any(call[1] == 'create-tags' for call in calls))


class RolloutTest(unittest.TestCase):
    def test_state_subprocess_timeout_covers_database_lock_waits(self):
        with patch.dict('os.environ', MOONHUB_COMPOSE_PROJECT_NAME='test'), \
                patch('subprocess.check_output', return_value='true') as run:
            for timeout, operations in [
                (45, ('state', 'attempt', 'release-targets')),
                (180, ('pause', 'change', 'roll', 'roll-restore', 'resume')),
            ]:
                for operation in operations:
                    with self.subTest(operation=operation):
                        production.state(operation, providers=[])
                        self.assertEqual(run.call_args.kwargs['timeout'], timeout)

    def test_retained_ami_must_be_a_private_encrypted_release_image_for_its_pool(self):
        ami = 'ami-' + '1' * 17
        old_revision = 'c' * 40
        image = dict(ami=ami, platform='Windows', bundle_sha256=MANIFEST)
        tags = [{'Key': key, 'Value': value} for key, value in {
            'MoonHubRelease': old_revision, 'MoonHubRunnerPool': 'windows',
            'MoonHubRuntimeSHA256': MANIFEST,
        }.items()]
        root = {'DeviceName': '/dev/sda1', 'Ebs': {'Encrypted': True, 'VolumeSize': 120}}
        record = dict(ImageId=ami, State='available', Public=False, Architecture='x86_64',
                      Platform='windows', Tags=tags, RootDeviceName='/dev/sda1', BlockDeviceMappings=[root])
        with patch.object(production, 'aws', return_value={'Images': [record]}) as aws:
            self.assertEqual(production.verify_ami('windows', image, None), ('/dev/sda1', 120))
            aws.assert_called_once_with('ec2', 'describe-images', '--owners', 'self', '--image-ids', ami)
            with self.assertRaisesRegex(RuntimeError, 'invalid provenance'):
                production.verify_ami('windows', image, REVISION)
            with self.assertRaisesRegex(RuntimeError, 'invalid provenance'):
                production.verify_ami('another-pool', image, None)
            record['Public'] = True
            with self.assertRaisesRegex(RuntimeError, 'invalid provenance'):
                production.verify_ami('windows', image, None)
            record['Public'] = False
            root['Ebs']['Encrypted'] = False
            with self.assertRaisesRegex(RuntimeError, 'invalid provenance'):
                production.verify_ami('windows', image, None)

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
        for outcome in ('success', 'failure', 'interrupted', 'rollback interrupted', 'rolling failure'):
            for retain_windows in (False, True):
                with self.subTest(outcome=outcome, retain_windows=retain_windows), tempfile.TemporaryDirectory() as directory:
                    self.exercise(Path(directory), outcome, retain_windows)

    def test_rolling_refresh_keeps_active_jobs_and_provider_enabled(self):
        with tempfile.TemporaryDirectory() as directory:
            self.exercise(Path(directory), 'rolling failure', False, rolling=True)

    def test_rolling_retry_recognizes_committed_config_before_journal_update(self):
        row = dict(id='1', name='linux', mode='asg', config={'template_version': '7'}, revision='22',
                   paused=0, applied=False, acknowledged=True, active=1)
        original = dict(row, config={'template_version': '6'}, revision='21')
        pool = dict(id='1', name='linux', template='lt-' + '1' * 17, groups=['linux-asg'])
        windows = dict(id='2', name='windows', template='lt-' + '2' * 17, groups=['windows-asg'])
        settings = {'pools': {'linux': pool, 'windows': windows}, 'canary': {'repository': 'operations/checkout'}}
        manifest = {'revision': REVISION, 'format': 2, 'retained_pools': ['windows'],
                    'pools': {'linux': {'platform': 'Linux', 'ami': 'ami-' + '1' * 17}}}
        saved = dict(manifest=MANIFEST, deployment_policy=production.digest(production.canonical(settings)),
                     before=[original], after=[dict(original, config=row['config'], revision='22')],
                     strategy='rolling', pools={'linux': {'ami': manifest['pools']['linux']['ami'], 'platform': 'Linux'},
                                                'windows': {'ami': 'ami-' + '2' * 17, 'platform': 'Windows'}},
                     runs=[])
        with tempfile.TemporaryDirectory() as directory:
            journal = Path(directory) / 'pending.json'
            journal.write_bytes(production.canonical(saved))
            journal.chmod(0o600)
            state_rows = [dict(row)]
            with patch.object(production, 'state', side_effect=lambda operation, **_: state_rows), \
                 patch.object(production, 'check_targets', return_value=[]), \
                 patch.object(production, 'verify_ami', return_value=('/dev/sda1', 40)), \
                 patch.object(production, 'group_ready', return_value=True), \
                 patch.object(production, 'poll', side_effect=lambda _, __, fn: fn()):
                production.rollout(settings, manifest, MANIFEST, Path(directory))
            self.assertFalse(journal.exists())

    def test_paused_asg_does_not_receive_canaries_or_resume(self):
        for outcome in ('success', 'failure', 'interrupted'):
            with self.subTest(outcome=outcome), tempfile.TemporaryDirectory() as directory:
                self.exercise(Path(directory), outcome, False, pause_linux=True)

    def test_revoked_asg_is_excluded_from_rollout(self):
        with tempfile.TemporaryDirectory() as directory:
            self.exercise(Path(directory), 'success', False, revoke_linux=True)

    def exercise(self, path, outcome, retain_windows, pause_linux=False, revoke_linux=False, rolling=False):
        pools = {
            'linux': dict(id='1', name='linux', group='release-linux', job='linux',
                          template='lt-' + '1' * 17, groups=['linux-asg']),
            'windows': dict(id='2', name='windows', group='release-windows', job='windows',
                            template='lt-' + '2' * 17, groups=['windows-asg']),
        }
        configs = {
            '1': {'execution_mode': 'linux-ci', 'template_version': '6', 'runner_image': 'linux:previous'},
            '2': {'execution_mode': 'windows-vm', 'template_version': '6'},
        }
        providers = {pool['id']: dict(id=pool['id'], name=name, mode='asg', config=configs[pool['id']],
                                     paused=int(pause_linux and name == 'linux'), revision='21', applied=True,
                                     acknowledged=True, active=int(rolling))
                     for name, pool in pools.items()}
        if revoke_linux:
            providers['1']['revoked'] = 1
        initial_pause = {key: row['paused'] for key, row in providers.items()}
        managed_ids = {'2'} if revoke_linux else {'1', '2'}
        canary_ids = {'2'} if pause_linux or revoke_linux else managed_ids
        settings = dict(canary={'repository': 'operations/checkout'}, pools=pools)
        retained_ami = 'ami-' + '2' * 17
        manifest = dict(format=1, revision=REVISION, pools={
            'linux': {'platform': 'Linux', 'ami': 'ami-' + '1' * 17},
            'windows': {'platform': 'Windows', 'ami': retained_ami},
        })
        if retain_windows:
            del manifest['pools']['windows']
            manifest.update(format=2, retained_pools=['windows'])
        operations, attempted = [], []
        failure = outcome in ('failure', 'rollback interrupted', 'rolling failure')
        pending = path / 'pending.json'
        receipt = path / f'{REVISION}-{MANIFEST}-{production.digest(production.canonical(settings))}.json'
        self_check = self

        def state(operation, **request):
            operations.append(operation)
            if operation == 'state':
                return [dict(providers[entry['id']]) for entry in request['providers']]
            if operation == 'release-targets':
                self.assertEqual({target['id'] for target in request['providers']}, managed_ids)
                self.assertEqual({target['id'] for target in request['targets']}, canary_ids)
                return True
            for snapshot in request['providers']:
                provider = providers[snapshot['id']]
                expected_revision = provider['revision']
                if operation not in ('roll', 'roll-restore'):
                    self.assertEqual(snapshot['revision'], expected_revision)
                self.assertEqual(snapshot['paused'], provider['paused'])
                if operation == 'roll':
                    self.assertEqual(provider['active'], 1)
                    provider.update(config=snapshot['changes'], revision=str(int(provider['revision']) + 1),
                                    acknowledged=True, applied=False)
                    snapshot['revision'] = provider['revision']
                elif operation == 'roll-restore':
                    provider.update(config=snapshot['changes'], revision=str(int(provider['revision']) + 1),
                                    acknowledged=True, applied=False)
                elif operation == 'change':
                    self.assertEqual(provider['paused'], 1)
                    provider.update(config=snapshot['changes'], revision=str(int(provider['revision']) + 1))
                    snapshot['revision'] = provider['revision']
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
                    if provider['id'] not in managed_ids:
                        continue
                    version = '6' if provider['config']['template_version'] == '6' else '7'
                    self_check.assertEqual(provider['config']['template_version'], version)
                    self_check.assertEqual(provider['paused'], initial_pause[provider['id']])
                if target['name'] == 'windows':
                    self_check.assertEqual(target['ami'], retained_ami)
                attempted.append(target['name'])
                return str(10 + len(attempted))

            def verify(self, target, number):
                if failure and target['name'] == 'windows':
                    raise RuntimeError('Windows checkout failed')
                return {'run': number}

            def cancel_many(self, numbers):
                operations.extend('cancel' for number in numbers)

        with patch.object(production, 'Canary', Canary), patch.object(production, 'state', state), \
             patch.object(production, 'verify_ami', return_value=('/dev/sda1', 40)), \
             patch.object(production, 'template', return_value={'ImageId': retained_ami}), \
             patch.object(production, 'stage_template', return_value='7'), \
             patch.object(production, 'group_ready', return_value=True), \
             patch.object(production, 'drain'):
            production.prepare(settings, manifest, MANIFEST, path, rolling=rolling)
            if not rolling:
                for provider in providers.values():
                    if provider['id'] in managed_ids:
                        provider['paused'] = 1
            if outcome == 'interrupted':
                saved = json.loads(pending.read_bytes())
                saved['runs'] = ['9']
                production.save(pending, saved)
                for row in saved['after']:
                    providers[row['id']].update(config=row['config'], revision=row['revision'], paused=initial_pause[row['id']])
                production.prepare(settings, manifest, MANIFEST, path)
            if outcome == 'rollback interrupted':
                with patch.object(production, 'restore', side_effect=RuntimeError('interrupted')), \
                     self.assertRaisesRegex(RuntimeError, 'Windows checkout failed.*interrupted'):
                    production.rollout(settings, manifest, MANIFEST, path)
                self.assertTrue(json.loads(pending.read_bytes())['rollback'])
                self.assertFalse(receipt.exists())
                production.prepare(settings, manifest, MANIFEST, path)
                self.assertNotIn('rollback', json.loads(pending.read_bytes()))
                failure = False
                attempted.clear()
            if failure:
                with self.assertRaisesRegex(RuntimeError, 'Windows checkout failed'):
                    production.rollout(settings, manifest, MANIFEST, path)
                for provider in providers.values():
                    self.assertEqual(provider['config'], configs[provider['id']])
                    self.assertEqual(provider['paused'], initial_pause[provider['id']])
                    revision = '21' if retain_windows and provider['id'] == '2' else '23'
                    self.assertEqual(provider['revision'], revision)
                self.assertIn('cancel', operations)
                self.assertFalse(pending.exists())
                self.assertFalse(receipt.exists())
            else:
                production.rollout(settings, manifest, MANIFEST, path)
                self.assertTrue(receipt.exists())
                expected_image = 'linux:previous' if revoke_linux else 'moonhub-linux-ci:release-' + REVISION
                self.assertEqual(providers['1']['config']['runner_image'], expected_image)
                self.assertEqual([row['paused'] for row in providers.values()], list(initial_pause.values()))
                if rolling:
                    self.assertIn('roll', operations)
                    self.assertNotIn('pause', operations)
                    self.assertNotIn('change', operations)
                    self.assertNotIn('resume', operations)
                    self.assertNotIn('drain', operations)
                    self.assertTrue(all(row['active'] == 1 for row in providers.values()))
                if outcome == 'interrupted':
                    self.assertIn('cancel', operations)
                    self.assertEqual([row['revision'] for row in providers.values()], ['22', '21' if retain_windows else '22'])
                    for row in providers.values():
                        row['acknowledged'] = True
                        row['applied'] = True
                operations.clear()
                production.prepare(settings, manifest, MANIFEST, path)
                production.rollout(settings, manifest, MANIFEST, path)
                self.assertEqual(set(operations), {'state', 'release-targets'})
            self.assertEqual(attempted, ['windows'] if pause_linux or revoke_linux else ['linux', 'windows'])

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
            self.assertEqual(kwargs['request']['LaunchTemplateData'],
                             {'ImageId': ami, 'BlockDeviceMappings': original['BlockDeviceMappings']})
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
          db.query(`CREATE TABLE moonhub_schema(version bigint PRIMARY KEY); INSERT INTO moonhub_schema VALUES(85);
            CREATE TABLE pipeline_provider(id BIGINT PRIMARY KEY, name TEXT, mode TEXT, paused BOOLEAN,
            config_json TEXT, config_revision INTEGER, observed_revision INTEGER, applied_revision INTEGER,
            control_status TEXT, controller_until_ms BIGINT, revoked BOOLEAN, repository_scope TEXT);
            INSERT INTO pipeline_provider VALUES (1,'linux','asg',true,'{}',6,6,5,'pending',${Date.now() + 60000},false,'all');
            INSERT INTO pipeline_provider VALUES (2,'windows','asg',false,'{"execution_mode":"windows-vm"}',1,1,1,'applied',0,false,'all');
            INSERT INTO pipeline_provider VALUES (3,'macos','asg',false,'{"execution_mode":"macos-vm"}',1,1,1,'applied',0,false,'all');
            CREATE TABLE pipeline_provider_repository(provider_id INTEGER, repository_id INTEGER);
            CREATE TABLE team(id INTEGER, name_key TEXT);
            INSERT INTO team VALUES (1,'ops');
            CREATE TABLE repository(id INTEGER, team_id INTEGER, name TEXT, ready BOOLEAN);
            INSERT INTO repository VALUES (1,1,'checkout',true);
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
            CREATE TABLE pipeline_job_attempt(id INTEGER, job_id INTEGER, provider_id INTEGER, conclusion TEXT, worker_id INTEGER, status TEXT DEFAULT 'running');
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
            assert.equal(db.query('SELECT paused FROM pipeline_provider').rows[0].paused, true);
            db.query("UPDATE pipeline_provider SET applied_revision=6,control_status='applied'");
            db.query('UPDATE moonhub_schema SET version=86');
            await runnerState(resume);
            assert.equal(db.query('SELECT paused FROM pipeline_provider').rows[0].paused, false);
            const targets = {operation:'release-targets', owner:'ops', repo:'checkout', providers, targets:[{id:'1',group:'linux'}]};
            await assert.rejects(runnerState(targets), /missing from the release policy: windows/);
            targets.providers.push({id:'2'});
            await runnerState(targets);
            db.query('UPDATE repository SET ready=false');
            await assert.rejects(runnerState(targets), /canary repository access/);
            db.query('UPDATE repository SET ready=true');
            db.query("UPDATE pipeline_provider SET repository_scope='selected' WHERE id=1");
            await assert.rejects(runnerState(targets), /cannot accept the canary repository/);
            db.query('INSERT INTO pipeline_provider_repository VALUES (1,1)');
            await runnerState(targets);
            db.query('INSERT INTO pipeline_runner_group_provider VALUES (1,2)');
            await assert.rejects(runnerState(targets), /exactly provider 1/);
            db.query('DELETE FROM pipeline_runner_group_provider WHERE provider_id=2; DELETE FROM pipeline_runner_group_repository');
            await assert.rejects(runnerState(targets), /canary repository access/);
            const attempt = {operation:'attempt', owner:'ops', repo:'checkout', number:'10', job:'linux', commit:'a'.repeat(40)};
            assert.equal((await runnerState(attempt)).checked_out, false);
            db.query("UPDATE pipeline_step SET state='success' WHERE step_id='verify-head'");
            assert.equal((await runnerState(attempt)).checked_out, true);
            await assert.rejects(runnerState({...attempt, commit:'b'.repeat(40)}), /exactly one canary attempt/);
          db.query("UPDATE pipeline_job_attempt SET conclusion=NULL,status='running' WHERE id=1; UPDATE pipeline_provider SET paused=false WHERE id=1");
            const activeProvider = {id:'1',name:'linux',mode:'asg',revision:'6',paused:0,config:{}};
            await assert.rejects(runnerState({operation:'change',providers:[{...activeProvider,changes:{template_version:'7'}}]}), /Pause linux/);
            db.query('UPDATE pipeline_provider SET paused=true WHERE id=1');
            activeProvider.paused = 1;
            await assert.rejects(runnerState({operation:'change',providers:[{...activeProvider,changes:{template_version:'7'}}]}), /Active job prevents replacing/);
            db.query('UPDATE pipeline_provider SET paused=false WHERE id=1');
            activeProvider.paused = 0;
            await runnerState({operation:'roll',providers:[{...activeProvider,changes:{template_version:'7'}}]});
            assert.equal(db.query('SELECT paused FROM pipeline_provider WHERE id=1').rows[0].paused, false);
            assert.equal(db.query('SELECT config_revision FROM pipeline_provider WHERE id=1').rows[0].config_revision, 7);
          })().catch(error => { console.error(error); process.exitCode = 1; }).finally(() => db.close());
        """
        result = subprocess.run(['node', '--no-warnings', '-e', script], cwd=production.ROOT.parent,
                                capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == '__main__':
    unittest.main()
