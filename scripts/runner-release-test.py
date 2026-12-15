import json
import subprocess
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
         'base_task_image': 'linux:base', 'base_task_id': 'sha256:' + '0' * 64,
         'disk_gib': 40, 'root_device': '/dev/sda1', 'selector': 'ubuntu-22.04'}
WINDOWS = {'platform': 'Windows', 'base_ami': 'ami-' + '1' * 17,
           'disk_gib': 120,
           'infrastructure': f'arn:aws:imagebuilder:{REGION}:{ACCOUNT}:infrastructure-configuration/windows'}


class ImageBuilderTest(unittest.TestCase):
    def test_exact_artifact_is_installed_and_tested_on_cold_boot(self):
        for pool in (LINUX, WINDOWS):
            document = release.component(pool, REVISION, 's3://runner/bundle', MANIFEST)
            build, test = document['phases']
            self.assertEqual(build['steps'][0]['inputs'][0]['source'], 's3://runner/bundle')
            self.assertIn(MANIFEST, json.dumps(build))
            self.assertEqual(test['name'], 'test')
            self.assertIn('execute --probe-environment', json.dumps(test))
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
        self.assertNotIn('create-image', [call[0] for call in calls])
        self.assertTrue(calls[1][1]['blockDeviceMappings'][0]['ebs']['encrypted'])

    def test_failed_cold_boot_prevents_a_release_ami(self):
        def aws(service, action, *args, **kwargs):
            if action == 'create-image':
                self.assertTrue(kwargs['request']['imageTestsConfiguration']['imageTestsEnabled'])
                return {'imageBuildVersionArn': 'failed-build'}
            if action == 'get-image':
                return {'image': {'state': {'status': 'FAILED', 'reason': 'cold boot failure'}}}
            return {}
        with patch.object(release, 'aws', aws), self.assertRaisesRegex(RuntimeError, 'cold boot failure'):
            release.prepare_image('windows', WINDOWS, REVISION, ACCOUNT, REGION, 's3://runner/bundle', MANIFEST, '10-2')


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
        production.save(policy, {'environments': [{'name': 'debian'}]})
        settings = dict(canary={}, dind={'debian': dind}, pools=pools)
        manifest = dict(revision=REVISION, pools={'linux': {'platform': 'Linux'}, 'windows': {'platform': 'Windows'}})
        operations, attempted = [], []
        failure = outcome in ('failure', 'rollback interrupted')
        pending = path / 'pending.json'
        receipt = path / f'{REVISION}.json'
        self_check = self

        def state(operation, **request):
            operations.append(operation)
            if operation == 'state':
                return [dict(providers[entry['id']]) for entry in request['providers']]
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
             patch.object(production, 'stage_template', return_value='7'), \
             patch.object(production, 'group_ready', return_value=True), \
             patch.object(production, 'drain'), patch.dict(production.os.environ, MOONHUB_DIND_ENVIRONMENTS_FILE=str(policy)):
            production.prepare(settings, manifest, MANIFEST, path)
            for provider in providers.values():
                provider['paused'] = 1
            if outcome == 'interrupted':
                saved = json.loads(pending.read_bytes())
                saved['runs'] = ['9']
                production.save(pending, saved)
                for row in saved['after']:
                    providers[row['id']].update(config=row['config'], revision=row['revision'], paused=0)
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
                    self.assertEqual(provider['paused'], 0)
                    self.assertEqual(provider['revision'], '23')
                self.assertIn('cancel', operations)
                self.assertFalse(pending.exists())
                self.assertFalse(receipt.exists())
            else:
                production.rollout(settings, manifest, MANIFEST, path)
                self.assertTrue(receipt.exists())
                self.assertEqual(providers['1']['config']['runner_image'], 'moonhub-linux-ci:release-' + REVISION)
                self.assertEqual([row['paused'] for row in providers.values()], [0, 0])
                if outcome == 'interrupted':
                    self.assertIn('cancel', operations)
                    self.assertTrue(all(row['revision'] == '22' for row in providers.values()))
                operations.clear()
                production.prepare(settings, manifest, MANIFEST, path)
                production.rollout(settings, manifest, MANIFEST, path)
                self.assertEqual(set(operations), {'state'})
            self.assertEqual(attempted, ['linux', 'windows', 'debian'])

    def test_canary_rejects_wrong_worker_image_or_provider(self):
        canary = object.__new__(production.Canary)
        canary.repository = 'operations/checkout'
        canary.commit = REVISION
        canary.request = lambda _: {'run': {'status': 'completed', 'conclusion': 'success', 'commit_sha': REVISION}}
        ami = 'ami-' + '1' * 17
        target = dict(name='linux', id='1', job='checkout', ami=ami)
        attempt = dict(provider='1', worker='i-' + '1' * 17, actual='success', environment=None)
        describe = {'Reservations': [{'Instances': [{'ImageId': ami}]}]}
        with patch.object(production, 'state', return_value=attempt), patch.object(production, 'aws', return_value=describe):
            self.assertEqual(canary.verify(target, '1')['worker'], attempt['worker'])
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
          const { DatabaseSync } = require('node:sqlite');
          const db = new DatabaseSync(':memory:');
          const assert = require('node:assert/strict');
          const { runnerState } = require('./deploy/production-runner-state.cjs');
          db.exec(`CREATE TABLE pipeline_provider(id INTEGER PRIMARY KEY, name TEXT, mode TEXT, paused INTEGER,
            config_json TEXT, config_revision INTEGER, observed_revision INTEGER, applied_revision INTEGER,
            control_status TEXT, controller_until_ms INTEGER, revoked INTEGER);
            INSERT INTO pipeline_provider VALUES (1,'linux','asg',1,'{}',6,6,5,'pending',${Date.now() + 60000},0);`);
          (async () => {
            const providers = [{id:'1',name:'linux',revision:'6',paused:1,config:{}}];
            const resume = {operation:'resume',providers};
            await assert.rejects(runnerState(db, resume), /configuration changed/);
            assert.equal(db.prepare('SELECT paused FROM pipeline_provider').get().paused, 1);
            db.exec("UPDATE pipeline_provider SET applied_revision=6,control_status='applied'");
            await runnerState(db, resume);
            assert.equal(db.prepare('SELECT paused FROM pipeline_provider').get().paused, 0);
          })().catch(error => { console.error(error); process.exitCode = 1; });
        """
        result = subprocess.run(['node', '--no-warnings', '-e', script], cwd=production.ROOT.parent,
                                capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == '__main__':
    unittest.main()
