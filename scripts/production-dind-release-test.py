"""Exercise release provenance, variant coverage and publication failure handling."""
import copy
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('release', Path(__file__).resolve().parents[1] / 'deploy/production-dind-release.py')
release = importlib.util.module_from_spec(spec)
spec.loader.exec_module(release)


class ReleaseTest(unittest.TestCase):
    def setUp(self):
        self.sha = 'a' * 40
        self.repository = 'registry.example/runner'
        self.preflight = {'managed': ['1', '2', '3'], 'before': {
            'revision': '7', 'config': {'runner_image': 'old:default', 'memory_mib': '3584'},
            'environments': [dict(id=str(index + 1), is_default=int(index == 0), ordinal=index,
                                  environment=dict(name=selector, selector=selector, architecture='x64', image='old:' + selector))
                             for index, selector in enumerate(release.SELECTORS)]}}
        self.images = {}
        for index, selector in enumerate(release.SELECTORS):
            self.images[release.tag(self.sha, selector)] = {
                'Id': 'sha256:' + str(index) * 64, 'Os': 'linux', 'Architecture': 'amd64',
                'RepoDigests': [self.repository + '@sha256:' + str(index) * 64],
                'Config': {'Labels': {release.REVISION_LABEL: self.sha, release.ARGS_LABEL: release.fingerprint(), release.ARGS_JSON_LABEL: json.dumps(release.build_arguments()),
                                      'io.moonhub.runner.environment': selector}}}
        self.pushes = []

    def docker(self, *args, host=None):
        if args[:2] == ('image', 'inspect'):
            image = args[2]
            if image not in self.images:
                raise subprocess.CalledProcessError(1, ['docker', *args])
            return json.dumps([self.images[image]])
        if args[0] == 'tag':
            self.images[args[2]] = copy.deepcopy(self.images[args[1]])
            return ''
        if args[0] == 'run':
            return 'b' * 64 + '  /usr/local/bin/moonhub-runner\n' + 'c' * 64 + '  /usr/local/bin/moonhub-runner-step'
        raise AssertionError(args)

    def push(self, args, **kwargs):
        self.pushes.append(args)

    def test_bake_covers_all_managed_variants_and_build_arguments(self):
        targets = release.bake('/committed/archive', self.sha, self.preflight)
        self.assertEqual(set(targets), {'ubuntu-22.04', 'ubuntu-24.04'})
        for selector, target in targets.items():
            self.assertEqual(target['args']['UBUNTU_VERSION'], selector.removeprefix('ubuntu-'))
            self.assertEqual(target['labels'][release.REVISION_LABEL], self.sha)
            self.assertEqual(target['platforms'], ['linux/amd64'])
            self.assertEqual(target['context'], '/committed/archive')
        with patch.dict(os.environ, {'MOONBIT_VERSION': 'different'}):
            self.assertNotEqual(release.fingerprint(), targets['ubuntu-22.04']['labels'][release.ARGS_LABEL])

    def test_manifest_records_every_digest_and_actual_binary_checksums(self):
        with patch.object(release, 'docker', self.docker), patch.object(release.subprocess, 'run', self.push):
            value = release.manifest(self.sha, self.repository, self.preflight)
            self.assertEqual(len(self.pushes), 3)
            self.assertEqual({v['selector'] for v in value['variants']}, set(release.SELECTORS))
            for variant in value['variants']:
                self.assertEqual(variant['runner_sha256'], 'b' * 64)
                self.assertEqual(variant['step_sha256'], 'c' * 64)
                self.assertEqual(variant['source_sha'], self.sha)
                self.images[variant['image']] = self.images[variant['local_image']]
            release.verify_release(value, 'unix:///real-dind.sock')
            value['variants'][1]['runner_sha256'] = 'd' * 64
            with self.assertRaisesRegex(ValueError, 'content differs'):
                release.verify_release(value, 'unix:///real-dind.sock')

    def test_pinned_digest_matches_across_image_stores_with_different_local_ids(self):
        mapping = self.ci_images()
        with patch.object(release, 'docker', self.docker):
            value = release.from_images(self.sha, '123-2', self.preflight, mapping)
            for variant in value['variants']:
                image = self.images[variant['image']]
                variant['image_id'] = image['Id']  # An existing format-1 manifest.
                self.images[variant['image']] = dict(image, Id='sha256:' + 'e' * 64)
            release.verify_release(value, 'unix:///dind.sock')
            self.images[value['variants'][0]['image']]['RepoDigests'] = [self.repository + '@sha256:' + 'f' * 64]
            with self.assertRaisesRegex(ValueError, 'content differs'):
                release.verify_release(value, 'unix:///dind.sock')

    def test_missing_wrong_architecture_userspace_source_or_arguments_never_pass_cache(self):
        image = release.tag(self.sha, 'ubuntu-22.04')
        original = copy.deepcopy(self.images[image])
        with patch.object(release, 'docker', self.docker), patch.object(release.subprocess, 'run', self.push):
            for field, invalid in [('Architecture', 'arm64'), ('Os', 'windows')]:
                self.images[image] = copy.deepcopy(original)
                self.images[image][field] = invalid
                with self.assertRaises(ValueError):
                    release.verify_source(image, self.sha, selector='ubuntu-22.04')
            for field in [release.REVISION_LABEL, release.ARGS_LABEL, 'io.moonhub.runner.environment']:
                self.images[image] = copy.deepcopy(original)
                self.images[image]['Config']['Labels'][field] = 'wrong'
                with self.assertRaises(ValueError):
                    release.verify_source(image, self.sha, selector='ubuntu-22.04')
            del self.images[image]
            with self.assertRaises(subprocess.CalledProcessError):
                release.manifest(self.sha, self.repository, self.preflight)

    def ci_images(self, image_set='123-2'):
        mapping = {}
        for selector in release.SELECTORS:
            value = copy.deepcopy(self.images[release.tag(self.sha, selector)])
            reference = value['RepoDigests'][0]
            local = release.tag(self.sha, selector, image_set)
            self.images[reference] = value
            self.images[local] = value
            mapping[selector] = dict(image=reference, local_image=local)
        return mapping

    def test_ci_manifest_uses_artifact_arguments_and_pins_batch_and_checksums(self):
        mapping = self.ci_images()
        with patch.object(release, 'docker', self.docker), patch.dict(os.environ, {'MOONBIT_VERSION': 'host-differs', 'MOONHUB_USE_CN_MIRRORS': '1'}):
            value = release.from_images(self.sha, '123-2', self.preflight, mapping)
            self.assertEqual(value['image_set'], '123-2')
            self.assertEqual(value['build_arguments']['MOONHUB_USE_CN_MIRRORS'], '0')
            self.assertEqual(len(value['variants']), 3)
            release.verify_release(value, 'unix:///dind.sock')
            for variant in value['variants']:
                self.assertIn('-ci-123-2', variant['local_image'])
                self.assertEqual(variant['runner_sha256'], 'b' * 64)

    def test_ci_rejects_missing_variant_wrong_batch_source_arguments_and_alias(self):
        mapping = self.ci_images()
        with patch.object(release, 'docker', self.docker):
            with self.assertRaises(ValueError):
                release.from_images(self.sha, '123-2', self.preflight, {'debian-12': mapping['debian-12']})
            for batch in ['345-1', 'invalid']:
                with self.assertRaises(ValueError):
                    release.from_images(self.sha, batch, self.preflight, mapping)
            target = mapping['ubuntu-22.04']['image']
            original = copy.deepcopy(self.images[target])
            for field in [release.REVISION_LABEL, release.ARGS_LABEL, release.ARGS_JSON_LABEL, 'io.moonhub.runner.environment']:
                self.images[target] = copy.deepcopy(original)
                self.images[target]['Config']['Labels'][field] = 'null' if field == release.ARGS_JSON_LABEL else 'wrong'
                with self.assertRaises(ValueError):
                    release.from_images(self.sha, '123-2', self.preflight, mapping)
            self.images[target] = original
            self.images[mapping['debian-12']['local_image']] = dict(original, Id='wrong-alias')
            with self.assertRaisesRegex(ValueError, 'local image differs'):
                release.from_images(self.sha, '123-2', self.preflight, mapping)

    def test_ci_explicit_fixed_policy_only_needs_debian_provenance(self):
        mapping = self.ci_images()
        self.preflight['managed'] = []
        with patch.object(release, 'docker', self.docker):
            value = release.from_images(self.sha, '123-2', self.preflight, {'debian-12': mapping['debian-12']})
            self.assertEqual([v['selector'] for v in value['variants']], ['debian-12'])
            self.assertEqual(release.journal(self.preflight, value)['after'], self.preflight['before'])

    def test_partial_publication_does_not_replace_durable_release_manifest(self):
        with tempfile.TemporaryDirectory() as directory:
            preflight = Path(directory) / 'preflight.json'
            output = Path(directory) / 'release.json'
            preflight.write_text(json.dumps(self.preflight))
            release.durable(str(output), {'preserve': 'previous release'})
            with patch.object(release, 'docker', self.docker), patch.object(release.subprocess, 'run', side_effect=[None, subprocess.CalledProcessError(1, ['docker', 'push'])]), patch('sys.argv', ['release', 'publish', '--preflight', str(preflight), '--revision', self.sha, '--repository', self.repository, '--output', str(output)]):
                with self.assertRaises(subprocess.CalledProcessError):
                    release.main()
            self.assertEqual(json.loads(output.read_text()), {'preserve': 'previous release'})

    def test_journal_changes_only_declared_bindings_and_reuses_identical_revision(self):
        self.preflight['managed'] = ['2']
        manifest = {'variants': [dict(selector=selector, image='new:' + selector) for selector in release.SELECTORS]}
        value = release.journal(self.preflight, manifest)
        self.assertEqual(value['after']['config'], value['before']['config'], 'pinned default changed')
        self.assertEqual(value['after']['environments'][0], value['before']['environments'][0])
        self.assertEqual(value['after']['environments'][2], value['before']['environments'][2])
        self.assertEqual(value['after']['environments'][1]['environment']['image'], 'new:ubuntu-22.04')
        self.assertEqual(value['after']['revision'], '8')
        repeated = release.journal(dict(managed=['2'], before=value['after']), manifest)
        self.assertEqual(repeated['after']['revision'], '8')

    def test_explicit_empty_policy_keeps_legacy_default_manually_pinned(self):
        before = dict(revision='7',config={'runner_image':'operator:fixed'},environments=[])
        manifest = {'variants':[dict(selector='debian-12',image='new:release')]}
        policy = dict(format=1,provider=dict(id='1',name='dind'),environments=[])
        fixed = release.journal(dict(before=before,managed=[],policy=policy),manifest)
        self.assertEqual(fixed['after'],before)
        legacy = release.journal(dict(before=before,managed=[],policy=None),manifest)
        self.assertEqual(legacy['after']['config']['runner_image'],'new:release')
        self.assertEqual(legacy['after']['revision'],'8')


if __name__ == '__main__':
    unittest.main()
