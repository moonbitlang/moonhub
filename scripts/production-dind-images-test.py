"""Exercise DinD retention across releases, retries and bounded filesystems."""
import contextlib
import importlib.util
import io
import json
import os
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


class RetentionTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name).resolve()
        self.data = self.root / 'bounded-dind'
        self.data.mkdir()
        self.state = self.root / 'deployed-images.json'
        self.host = 'unix:///run/dind/docker.sock'
        self.host_images = {}
        self.inner = {}
        self.containers = []
        self.removed = []
        self.free = 12 * GIB
        self.inodes = 100000
        self.checked = []
        self.current = self.add_image(1)
        self.previous = self.add_image(2)
        self.target = self.add_image(3, loaded=False)
        self.startup = self.current
        self.race = False
        self.history_size = str(2 * GIB)
        self.history_calls = 0
        stack = contextlib.ExitStack()
        self.addCleanup(stack.close)
        stack.enter_context(patch.object(images, 'docker', self.docker))
        stack.enter_context(patch.object(images.os, 'statvfs', self.statvfs))
        stack.enter_context(contextlib.redirect_stdout(io.StringIO()))

    def add_image(self, number, loaded=True, tag=None, revision=None):
        revision = revision or f'{number:040x}'
        # Real release tags use the prefix, which must be distinct in this fixture.
        revision = f'{number:012x}' + revision[-28:]
        reference = tag or 'moonhub-runner:' + revision[:12]
        image = {'Id': 'sha256:' + revision, 'Size': 2 * GIB, 'RepoTags': [reference],
                 'Config': {'Labels': {'org.opencontainers.image.revision': revision}}}
        self.host_images[reference] = image
        if loaded:
            self.inner[reference] = image
        return reference

    def statvfs(self, directory):
        self.checked.append(directory)
        # The host has abundant space; only the actual DinD mount is bounded.
        return types.SimpleNamespace(f_bavail=self.free if directory == str(self.data) else 1000 * GIB,
                                     f_frsize=1, f_favail=self.inodes)

    def docker(self, args, host=None):
        if host is None:
            if args[:2] == ['image', 'history']:
                self.assertEqual(args, ['image', 'history', '--no-trunc', '--human=false', '--format', '{{.Size}}', self.target])
                self.history_calls += 1
                return self.history_size
            if args == ['ps', '-q']:
                return 'daemon'
            if args == ['inspect', 'daemon']:
                return json.dumps([{'Config': {'Hostname': 'dedicated-dind'}, 'Mounts': [
                    {'Source': '/run/dind', 'Destination': '/run/dind'},
                    {'Source': str(self.data), 'Destination': '/var/lib/docker'}]}])
        else:
            self.assertEqual(host, self.host)
            if args == ['info', '--format', '{{json .}}']:
                return json.dumps({'Name': 'dedicated-dind', 'DockerRootDir': '/var/lib/docker'})
            if args == ['ps', '-aq']:
                return '\n'.join(str(index) for index in range(len(self.containers)))
            if args[0] == 'inspect':
                return json.dumps([{'Image': self.inner[self.containers[int(index)]]['Id']} for index in args[1:]])
            if args[:2] == ['image', 'ls']:
                if '--no-trunc' in args:
                    return '\n'.join(image['Id'] for image in self.inner.values())
                return '\n'.join(self.inner)
            if args[:2] == ['image', 'rm']:
                self.assertEqual(len(args), 3, 'retention must never force removal')
                if self.race:
                    raise subprocess.CalledProcessError(1, ['docker', *args])
                self.removed.append(args[2])
                self.inner.pop(args[2])
                self.free += GIB
                return ''
        if args[:2] == ['image', 'inspect']:
            source = self.inner if host else self.host_images
            result = []
            for reference in args[2:]:
                found = source.get(reference) or next((image for image in source.values() if image['Id'] == reference), None)
                if found is None:
                    raise subprocess.CalledProcessError(1, ['docker', *args])
                result.append(found)
            return json.dumps(result)
        self.fail(f'Unexpected Docker operation: {host}, {args}')

    def journal(self, current=None, previous=None):
        images.save_state(str(self.state), current or self.current, previous or self.previous)

    def run_policy(self, operation):
        arguments = ['images.py', operation, '--socket', self.host, '--image', self.target,
                     '--current', self.current, '--startup', self.startup, '--state', str(self.state)]
        with patch('sys.argv', arguments):
            images.main()

    def test_first_upgrade_preserves_unknown_recovery_until_verified_commit(self):
        obsolete = self.add_image(4)
        self.run_policy('prepare')
        self.assertFalse(self.removed)
        self.assertFalse(self.state.exists())
        self.inner[self.target] = self.host_images[self.target]
        self.run_policy('commit')
        self.assertEqual(set(self.inner), {self.target, self.current})
        self.assertIn(obsolete, self.removed)
        self.assertEqual(json.loads(self.state.read_text()),
                         {'format': 1, 'current': self.target, 'previous': self.current})
        self.assertEqual(self.state.stat().st_mode & 0o777, 0o600)

    def test_retention_prunes_obsolete_ci_batches(self):
        self.journal()
        obsolete = self.add_image(4, tag='moonhub-runner:000000000004-ci-123-2')
        unrelated = self.add_image(5, tag='moonhub-runner:000000000005-ci-dev')
        self.run_policy('prepare')
        self.assertIn(obsolete, self.removed)
        self.assertIn(unrelated, self.inner)

    def test_first_production_upgrade_uses_layer_bytes_instead_of_containerd_disk_usage(self):
        # Failed master deployment 42584500845: three classic-store images, no
        # journal yet, and a containerd source reporting blobs + unpacked bytes.
        self.add_image(4)
        self.free = 5004107776
        self.inodes = 456331
        self.host_images[self.target]['Size'] = 2380070031
        self.history_size = '1000000000\n781686272\n0'
        self.run_policy('prepare')
        self.assertFalse(self.removed)
        self.assertFalse(self.state.exists())
        self.assertEqual(self.history_calls, 1)
        self.inner[self.target] = self.host_images[self.target]
        self.run_policy('commit')
        self.assertEqual(set(self.inner), {self.target, self.current})

    def test_unknown_or_invalid_layer_sizes_fail_closed_before_import(self):
        for value in ['', 'unknown', '1.78GB', '-1', '0\n0']:
            with self.subTest(history=value):
                self.history_size = value
                with self.assertRaisesRegex(ValueError, 'layer sizes'):
                    self.run_policy('prepare')
                self.assertFalse(self.removed)
                self.assertFalse(self.state.exists())

    def test_repeated_deployments_and_retries_keep_current_and_previous(self):
        self.journal()
        self.add_image(4)
        for number in range(5, 10):
            self.target = self.add_image(number, loaded=False)
            self.startup = self.current
            self.run_policy('prepare')
            self.assertEqual(set(self.inner), {self.current, self.previous})
            self.inner[self.target] = self.host_images[self.target]
            self.run_policy('commit')
            old_current = self.current
            self.assertEqual(set(self.inner), {self.target, old_current})
            self.current = self.target
            self.startup = self.current
            self.run_policy('prepare')
            self.run_policy('commit')
            self.assertEqual(json.loads(self.state.read_text())['previous'], old_current)
            self.assertEqual(set(self.inner), {self.current, old_current})
            self.previous = old_current

    def test_preimport_cleanup_reclaims_space_without_removing_candidate(self):
        self.journal()
        obsolete = self.add_image(4)
        self.inner[self.target] = self.host_images[self.target]
        self.free = GIB // 2
        self.run_policy('prepare')
        self.assertEqual(self.removed, [obsolete])
        self.assertIn(self.target, self.inner)
        self.assertEqual(self.checked, [str(self.data)])
        self.assertEqual(self.history_calls, 0, 'reused image unnecessarily required source history')

    def test_in_use_images_unrelated_repositories_and_mismatched_labels_are_preserved(self):
        self.journal()
        in_use = self.add_image(4)
        self.containers = [in_use]
        unrelated = self.add_image(5, tag='another-project:latest')
        unlabelled = self.add_image(6)
        self.inner[unlabelled]['Config']['Labels'] = None
        mismatched = self.add_image(7, tag='moonhub-runner:ffffffffffff')
        self.run_policy('prepare')
        self.assertFalse(self.removed)
        self.assertTrue({in_use, unrelated, unlabelled, mismatched}.issubset(self.inner))

    def test_release_preflight_prunes_only_unreferenced_managed_images_when_inventory_is_protected(self):
        self.journal()
        obsolete = self.add_image(4)
        configured = self.add_image(5)
        in_use = self.add_image(6)
        unrelated = self.add_image(7, tag='another-project:latest')
        unlabelled = self.add_image(8)
        self.inner[unlabelled]['Config']['Labels'] = None
        mismatched = self.add_image(9, tag='moonhub-runner:ffffffffffff')
        self.containers = [in_use]
        protect = self.root / 'inventory.json'
        protect.write_text(json.dumps({'protected_images':[configured]}))
        self.inner[self.target] = self.host_images[self.target]
        self.free = 0
        arguments = ['images.py','prepare','--socket',self.host,'--image',self.target,
                     '--current',self.current,'--startup',self.startup,'--state',str(self.state),
                     '--protect-file',str(protect),'--prune-obsolete']
        with patch('sys.argv',arguments):
            images.main()
        self.assertEqual(self.removed,[obsolete])
        self.assertTrue({self.current,self.previous,self.target,configured,in_use,unrelated,unlabelled,mismatched}.issubset(self.inner))
        self.assertEqual(self.checked,[str(self.data)])

    def test_release_preflight_does_not_prune_without_matching_recovery_state(self):
        obsolete = self.add_image(4)
        protect = self.root / 'inventory.json'
        protect.write_text(json.dumps({'protected_images':[]}))
        self.free = 0
        arguments = ['images.py','prepare','--socket',self.host,'--image',self.target,
                     '--current',self.current,'--startup',self.startup,'--state',str(self.state),
                     '--protect-file',str(protect),'--prune-obsolete']
        with patch('sys.argv',arguments):
            with self.assertRaisesRegex(ValueError,'Insufficient DinD'):
                images.main()
        self.assertNotIn(obsolete,self.removed)

    def test_release_preflight_prune_preserves_recovery_and_environment_images(self):
        self.journal()
        obsolete = self.add_image(4)
        environment = self.add_image(5)
        active = self.add_image(6)
        self.containers = [active]
        protect = self.root / 'inventory.json'
        protect.write_text(json.dumps({'protected_images':[environment]}))
        self.inner[self.target] = self.host_images[self.target]
        self.free = 0
        arguments = ['images.py','prepare','--socket',self.host,'--image',self.target,
                     '--current',self.current,'--startup',self.startup,'--state',str(self.state),
                     '--protect-file',str(protect),'--prune-obsolete']
        with patch('sys.argv',arguments):
            images.main()
        self.assertEqual(self.removed,[obsolete])
        self.assertTrue({self.current,self.previous,self.target,environment,active}.issubset(self.inner))

    def test_low_bytes_or_inodes_stop_before_import_and_preserve_journal(self):
        self.journal()
        before = self.state.read_bytes()
        for free, inodes in [(4 * GIB, 100000), (12 * GIB, 100)]:
            with self.subTest(free=free, inodes=inodes):
                self.free, self.inodes = free, inodes
                with self.assertRaisesRegex(ValueError, 'Insufficient DinD'):
                    self.run_policy('prepare')
                self.assertEqual(self.state.read_bytes(), before)
                self.assertFalse(self.removed)
                self.assertTrue(self.checked and all(path == str(self.data) for path in self.checked))

    def test_status_never_prunes_and_same_tag_with_wrong_revision_needs_import_space(self):
        self.journal()
        self.add_image(4)
        self.run_policy('check')
        self.assertFalse(self.removed)
        self.inner[self.target] = {**self.host_images[self.target], 'Config': {'Labels': {
            'org.opencontainers.image.revision': 'f' * 40}}}
        self.free = 2 * GIB
        with self.assertRaisesRegex(ValueError, 'Insufficient DinD'):
            self.run_policy('check')
        self.assertFalse(self.removed)

    def test_corrupt_state_and_changed_configuration_do_not_prune_recovery(self):
        obsolete = self.add_image(4)
        self.state.write_text('{"format":1}')
        with self.assertRaisesRegex(ValueError, 'Invalid image retention'):
            self.run_policy('prepare')
        self.assertFalse(self.removed)
        self.journal(current=obsolete)
        self.run_policy('prepare')
        self.assertFalse(self.removed)

    def test_unknown_data_mount_is_rejected_and_concurrent_references_are_not_forced(self):
        self.journal()
        self.add_image(4)
        real_docker = self.docker
        with patch.object(images, 'docker', lambda args, host=None: '[]' if host is None and args[0] == 'inspect' else real_docker(args, host)):
            with self.assertRaisesRegex(ValueError, 'resolve the DinD data mount'):
                self.run_policy('prepare')
        self.assertFalse(self.removed)
        self.race = True
        with self.assertRaises(subprocess.CalledProcessError):
            self.run_policy('prepare')
        self.assertFalse(self.removed)

    def test_digest_import_is_reused_without_requiring_the_host_tag_in_dind(self):
        image = self.host_images[self.target].copy()
        image['RepoTags'] = []
        reference = 'registry.example/runner@sha256:' + 'a' * 64
        self.inner[reference] = image
        self.free = GIB
        images.check_space(self.host,self.target,str(self.data))
        self.assertEqual(self.history_calls,0)

    def test_managed_batch_reserves_space_for_all_variants_and_preserves_history(self):
        second = self.add_image(9, loaded=False, tag='moonhub-runner:ubuntu-22.04')
        obsolete = self.add_image(8)
        original = self.docker
        def batch_docker(args, host=None):
            if host is None and args[:2] == ['image', 'history'] and args[-1] == second:
                return self.history_size
            return original(args, host)
        self.free = 6 * GIB
        with patch.object(images, 'docker', batch_docker):
            images.check_space(self.host,self.target,str(self.data))
            with self.assertRaisesRegex(ValueError, 'Insufficient'):
                images.check_space(self.host,self.target,str(self.data),[self.target,second])
        images.save_state(str(self.state),self.current,self.previous)
        protect = self.root / 'inventory.json'
        protect.write_text(json.dumps({'protected_images':[obsolete,self.current,self.previous]}))
        self.free = 12 * GIB
        with patch('sys.argv',['images','prepare','--socket',self.host,'--image',self.target,'--current',self.current,'--startup',self.startup,'--state',str(self.state),'--protect-file',str(protect)]):
            images.main()
        self.assertEqual(self.removed,[])


if __name__ == '__main__':
    unittest.main()
