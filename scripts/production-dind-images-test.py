"""Exercise DinD release retention and filesystem headroom."""
import contextlib
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import tempfile
import types
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('images', Path(__file__).resolve().parents[1] / 'deploy/production-dind-images.py')
images = importlib.util.module_from_spec(spec)
spec.loader.exec_module(images)
GIB = 1024 ** 3
REPOSITORY = '123456789012.dkr.ecr.us-west-2.amazonaws.com/moonhub-release/runner'


class RetentionTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.host = 'unix:///run/dind/docker.sock'
        self.inner = {}
        self.containers = []
        self.removed = []
        self.free = 12 * GIB
        self.inodes = 100000
        self.history_size = str(2 * GIB)
        self.history_calls = []
        self.race = False
        self.current = self.add_image(1)
        self.previous = self.add_image(2)
        self.target = self.add_image(3, loaded=False)
        self.variants = [self.target]
        self.startup = self.current['image']
        self.configured = [self.current['image']]
        self.switch = {'before': {'config': {'runner_image': self.current['image']}, 'environments': []}}
        self.current_release = self.root / 'current-release.json'
        stack = contextlib.ExitStack()
        self.addCleanup(stack.close)
        stack.enter_context(patch.object(images, 'docker', self.docker))
        stack.enter_context(patch.object(images.os, 'statvfs', self.statvfs))
        stack.enter_context(contextlib.redirect_stdout(io.StringIO()))

    def add_image(self, number, loaded=True, local=False, selector='debian-12', tag=None, repository=REPOSITORY):
        revision = f'{number:012x}' + 'a' * 28
        digest = repository + '@sha256:' + f'{number:064x}'
        tag = tag or 'moonhub-runner:' + revision[:12] + '-ci-123-2' + ('' if selector == 'debian-12' else '-' + selector)
        variant = {'image': tag if local else digest, 'local_image': tag}
        if loaded:
            self.load(variant, revision, selector)
        return variant

    def load(self, variant, revision, selector='debian-12'):
        reference = variant['image']
        self.inner[reference] = {
            # Inner and outer stores can expose different IDs for a pinned digest.
            'Id': 'sha256:' + revision + 'f' * 24,
            'RepoTags': [] if '@' in reference else [reference],
            'RepoDigests': [reference] if '@' in reference else [],
            'Config': {'Labels': {images.REVISION_LABEL: revision, 'io.moonhub.runner.environment': selector,
                                  'io.moonhub.build.arguments': 'a' * 64}},
        }

    def statvfs(self, directory):
        self.assertEqual(directory, str(self.root / 'bounded-dind'))
        return types.SimpleNamespace(f_bavail=self.free, f_frsize=1, f_favail=self.inodes)

    def docker(self, args, host=None):
        if host is None:
            if args[:2] == ['image', 'history']:
                self.assertEqual(args[2:-1], ['--no-trunc', '--human=false', '--format', '{{.Size}}'])
                self.history_calls.append(args[-1])
                return self.history_size
            if args == ['ps', '-q']:
                return 'daemon'
            if args == ['inspect', 'daemon']:
                return json.dumps([{'Config': {'Hostname': 'dedicated-dind'}, 'Mounts': [
                    {'Source': '/run/dind', 'Destination': '/run/dind'},
                    {'Source': str(self.root / 'bounded-dind'), 'Destination': '/var/lib/docker'}]}])
        else:
            self.assertEqual(host, self.host)
            if args == ['info', '--format', '{{json .}}']:
                return json.dumps({'Name': 'dedicated-dind', 'DockerRootDir': '/var/lib/docker'})
            if args == ['ps', '-aq']:
                return '\n'.join(str(index) for index in range(len(self.containers)))
            if args[0] == 'inspect':
                return json.dumps([{'Image': self.inner[self.containers[int(index)]]['Id']} for index in args[1:]])
            if args == ['image', 'ls', '-aq', '--no-trunc']:
                return '\n'.join(image['Id'] for image in self.inner.values())
            if args[:2] == ['image', 'rm']:
                self.assertEqual(args[2:-1], ['--no-prune'], 'retention must never force removal')
                if self.race:
                    raise subprocess.CalledProcessError(1, ['docker', *args])
                self.removed.append(args[-1])
                self.inner.pop(args[-1])
                self.free += GIB
                return ''
            if args[:2] == ['image', 'inspect']:
                references = {image['Id']: image for image in self.inner.values()} | self.inner
                try:
                    return json.dumps([references[reference] for reference in args[2:]])
                except KeyError as error:
                    raise subprocess.CalledProcessError(1, ['docker', *args]) from error
        self.fail(f'Unexpected Docker operation: {host}, {args}')

    def run_policy(self, operation):
        inventory = self.root / 'inventory.json'
        inventory.write_text(json.dumps({'protected_images': self.configured}))
        manifest = self.root / 'manifest.json'
        manifest.write_text(json.dumps({'variants': self.variants}))
        switch = self.root / 'switch.json'
        switch.write_text(json.dumps(self.switch))
        arguments = ['images.py', operation, '--socket', self.host, '--inventory', str(inventory),
                     '--current-release', str(self.current_release), '--startup', self.startup, '--repository', REPOSITORY]
        if operation == 'prepare':
            arguments.extend(['--manifest', str(manifest), '--switch-journal', str(switch)])
        elif operation == 'prune':
            self.current_release.write_text(json.dumps({'release': {'variants': self.variants}}))
        with patch('sys.argv', arguments):
            images.main()

    def test_prepare_reclaims_previous_release_without_legacy_retention_state(self):
        self.free = 4 * GIB
        self.inner[self.previous['image']]['Config']['Labels'] = {images.REVISION_LABEL: '000000000002' + 'a' * 28}
        self.run_policy('prepare')
        self.assertEqual(self.removed, [self.previous['image']])
        self.assertEqual(set(self.inner), {self.current['image']})
        self.assertEqual(self.history_calls, [self.target['local_image']])

    def test_prepare_protects_prior_batch_and_pending_candidate_variants(self):
        prior_ubuntu = self.add_image(4, selector='ubuntu-22.04')
        self.current_release.write_text(json.dumps({'release': {'variants': [self.current, prior_ubuntu]}}))
        self.load(self.target, '000000000003' + 'a' * 28)
        candidate_ubuntu = self.add_image(6, selector='ubuntu-24.04')
        self.variants.append(candidate_ubuntu)
        self.free = 0
        self.run_policy('prepare')
        self.assertEqual(self.removed, [self.previous['image']])
        self.assertEqual(set(self.inner), {variant['image'] for variant in [self.current, prior_ubuntu, *self.variants]})
        self.assertEqual(self.history_calls, [])

    def test_prune_keeps_only_verified_batch_across_successive_releases(self):
        for number in [3, 4, 5]:
            self.target = self.add_image(number)
            self.variants = [self.target]
            self.startup = self.target['image']
            self.configured = [self.target['image']]
            self.run_policy('prune')
            self.run_policy('prune')
            self.assertEqual(set(self.inner), {self.target['image']})

    def test_keeps_current_pins_recovery_bindings_and_container_ids(self):
        pinned = self.add_image(4)
        in_use = self.add_image(5)
        before = self.add_image(6)
        self.configured.append(pinned['image'])
        self.switch['before']['environments'] = [{'environment': before}]
        self.containers = [in_use['image']]
        self.run_policy('prepare')
        self.assertEqual(self.removed, [self.previous['image']])
        self.assertEqual(set(self.inner), {variant['image'] for variant in [self.current, pinned, in_use, before]})

    def test_removes_legacy_and_ci_distro_tags_and_preserves_unrecognized_images(self):
        old_tag = self.add_image(4, local=True, tag='moonhub-runner:000000000004')
        ubuntu = self.add_image(5, local=True, selector='ubuntu-22.04')
        unrelated = self.add_image(6, repository='registry.example/runner')
        unlabelled = self.add_image(7)
        self.inner[unlabelled['image']]['Config']['Labels'] = None
        mismatch = self.add_image(8, local=True, tag='moonhub-runner:ffffffffffff')
        self.run_policy('prepare')
        self.assertCountEqual(self.removed, [self.previous['image'], old_tag['image'], ubuntu['image']])
        self.assertEqual(set(self.inner), {variant['image'] for variant in [self.current, unrelated, unlabelled, mismatch]})

    def test_missing_live_or_verified_image_stops_cleanup(self):
        self.configured.append(self.target['image'])
        with self.assertRaises(subprocess.CalledProcessError):
            self.run_policy('prepare')
        self.configured = [self.current['image']]
        with self.assertRaises(subprocess.CalledProcessError):
            self.run_policy('prune')
        self.assertEqual(self.removed, [])

    def test_incomplete_switch_prevents_pruning_the_recovery_image(self):
        (self.root / 'pending-release.json').write_text('{}')
        for operation in ['prepare', 'prune']:
            with self.subTest(operation=operation), self.assertRaisesRegex(ValueError, 'Unfinished DinD recovery'):
                self.run_policy(operation)
        self.assertEqual(self.removed, [])

    def test_headroom_counts_missing_variants_and_uncompressed_layers(self):
        self.history_size = '1000000000\n781686272\n0'
        self.free = 5004107776
        self.run_policy('prepare')
        self.variants.append(self.add_image(4, loaded=False, selector='ubuntu-24.04'))
        with self.assertRaisesRegex(ValueError, 'Insufficient DinD'):
            self.run_policy('prepare')
        self.assertEqual(self.history_calls[-2:], [variant['local_image'] for variant in self.variants])

    def test_unknown_layer_sizes_and_low_capacity_fail_before_import(self):
        for value in ['', 'unknown', '1.78GB', '-1', '0\n0']:
            self.history_size = value
            with self.subTest(history=value), self.assertRaisesRegex(ValueError, 'layer sizes'):
                self.run_policy('prepare')
        self.history_size = '1234'
        for free, inodes in [(GIB, 100000), (12 * GIB, 100)]:
            self.free, self.inodes = free, inodes
            with self.subTest(free=free, inodes=inodes), self.assertRaisesRegex(ValueError, 'Insufficient DinD'):
                self.run_policy('prepare')

    def test_headroom_is_read_only(self):
        self.run_policy('headroom')
        self.assertEqual(self.removed, [])
        self.assertEqual(self.history_calls, [])

    def test_unknown_data_mount_and_docker_deletion_conflict(self):
        def unknown_mount(args, host=None):
            return '[]' if host is None and args[0] == 'inspect' else self.docker(args, host)
        with patch.object(images, 'docker', unknown_mount):
            with self.assertRaisesRegex(ValueError, 'resolve the DinD data mount'):
                self.run_policy('prepare')
        self.race = True
        with self.assertRaises(subprocess.CalledProcessError):
            self.run_policy('prepare')
        self.assertEqual(self.removed, [])


if __name__ == '__main__':
    unittest.main()
