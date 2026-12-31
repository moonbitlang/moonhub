import json
import runpy
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


class Migration(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.manifest = self.root / 'plan.json'
        self.repo = self.root / 'alice' / 'demo.git'
        self.git('init', '--bare', '-q', str(self.repo))
        tree = self.git('mktree')
        base = self.git('commit-tree', tree, '-m', 'base')
        head = self.git('commit-tree', tree, '-p', base, '-m', 'head')
        merge = self.git('commit-tree', tree, '-p', base, '-p', head, '-m', 'candidate')
        self.row = dict(repository=7, owner='alice', name='demo', ready=True, mr=32,
                        number=2, generation=1, status='open', target='main', current=1, available=True,
                        draft=False, publishing_batch=False,
                        job=None, job_version=None, linked_candidates=None, result=None, merged=None, version=1, branch='main',
                        head=head, base=base, ancestor=base, tree=tree)
        self.prefix = 'refs/moonhub/mr/32/1/'
        self.merge = merge
        for name, sha in [('source', head), ('target', base), ('tree', tree), ('candidate', merge)]:
            self.git('update-ref', self.prefix + name, sha)
        self.original = self.git('show-ref')

    def git(self, *args):
        return subprocess.check_output(['git', '--git-dir=' + str(self.repo),
                                        '-c', 'user.name=Fixture', '-c', 'user.email=test@example.org',
                                        *args], input='', text=True).strip()

    def step(self, action, error=None, *options):
        summary = dict(schema=87, repositories=1, requests=1, revisions=1,
                       unmapped=0, unlinked_runs=0, running_jobs=0, legacy_run_refs=0)
        proc = subprocess.run([sys.executable, Path(__file__).with_name('pr-sha-refs.py'),
                               action, self.manifest, '--root', self.root, *options], text=True,
                              input=json.dumps(summary) + '\n' + json.dumps(self.row),
                              capture_output=True)
        if error:
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn(error, proc.stderr)
        else:
            self.assertEqual(proc.returncode, 0, proc.stderr)

    def test_migration_blocks_replacement_refs_even_when_packed(self):
        self.git('replace', self.row['head'], self.row['base'])
        self.git('pack-refs', '--all')
        self.step('plan', 'refs/replace/' + self.row['head'])
        self.assertFalse(self.manifest.exists())

    def test_plan_checks_only_transaction_locks(self):
        for name, phase in [(self.prefix + 'target.lock', 'create'),
                            ('refs/pull/2/head.lock', 'create'),
                            ('packed-refs.lock', 'cleanup')]:
            lock = self.repo / name
            lock.parent.mkdir(parents=True, exist_ok=True)
            lock.touch()
            self.step('plan', f'{self.repo}: {phase} blocked by Git lock {lock}')
            self.assertFalse(self.manifest.exists())
            self.assertEqual(self.git('show-ref'), self.original)
            lock.unlink()
        unrelated = self.repo / 'refs/pull/42/head.lock'
        unrelated.parent.mkdir(parents=True)
        unrelated.touch()
        self.step('plan')
        self.step('create')
        lock = self.repo / 'packed-refs.lock'
        lock.touch()
        self.step('create')  # Already published, no remaining create transactions.
        proof = self.root / 'evidence.json'
        self.step('verify', 'cleanup blocked by Git lock', '--evidence', proof)
        self.assertFalse(proof.exists())
        self.step('cleanup', 'packed-refs.lock')
        lock.unlink()
        self.step('cleanup')
        lock.touch()
        self.step('cleanup')
        self.assertTrue(unrelated.exists())

    def test_online_retry_has_one_shared_deadline(self):
        inventory = runpy.run_path(str(Path(__file__).with_name('pr-sha-refs.py')))['inventory']
        summary = dict(schema=87, repositories=1, requests=1, revisions=1,
                       unmapped=0, unlinked_runs=0, running_jobs=0, legacy_run_refs=0)
        lock = self.repo / (self.prefix + 'target.lock')
        lock.touch()
        with patch('time.sleep', side_effect=lambda _: lock.unlink()) as retry:
            inventory(map(json.dumps, [summary, self.row]), self.root, online=True)
            retry.assert_called_once()
        lock.touch()
        with patch('time.monotonic', side_effect=[0, 0.99, 1]), patch('time.sleep') as retry:
            with self.assertRaisesRegex(ValueError, 'target.lock'):
                inventory(map(json.dumps, [summary, self.row]), self.root, online=True)
            retry.assert_called_once()
            self.assertLessEqual(retry.call_args.args[0], 0.011)
        self.assertTrue(lock.exists())

    def test_retry_and_recovery(self):
        self.step('plan')
        self.assertEqual(self.git('show-ref'), self.original)
        for action in ['create', 'create', 'verify', 'rollback', 'rollback']:
            self.step(action)
        self.assertEqual(self.git('show-ref'), self.original)
        for action in ['create', 'verify', 'cleanup', 'cleanup', 'verify-clean']:
            self.step(action)
        self.git('gc', '--prune=now')
        self.step('verify-clean')
        self.assertEqual(self.git('rev-parse', 'refs/pull/2/head'), self.row['head'])
        self.assertEqual(self.git('rev-parse', 'refs/pull/2/merge'), self.merge)
        for ref in ['target', 'tree']:
            self.assertEqual(self.git('rev-parse', 'refs/moonhub/current/2/' + ref),
                             self.row['base' if ref == 'target' else 'tree'])
        self.assertNotIn('refs/moonhub/archive/' + self.merge, self.git('show-ref'))
        self.assertEqual(len(self.git('show-ref').splitlines()), 7)

    def test_migrate_revision_with_only_source_and_target_refs(self):
        for suffix in ['candidate', 'tree']:
            self.git('update-ref', '-d', self.prefix + suffix)
        original = self.git('show-ref')
        for action in ['plan', 'create', 'verify', 'rollback']:
            self.step(action)
        self.assertEqual(self.git('show-ref'), original)
        for action in ['create', 'cleanup', 'verify-clean']:
            self.step(action)
        tree = self.row['tree']
        for ref in ['refs/moonhub/archive/' + tree, 'refs/moonhub/current/2/tree']:
            self.assertEqual(self.git('rev-parse', ref), tree)
        self.assertNotIn(self.prefix, self.git('show-ref'))

    def test_legacy_tree_ref_must_match_when_present(self):
        self.git('update-ref', self.prefix + 'tree', self.row['head'])
        self.step('plan', 'ref collision')

    def test_legacy_source_and_target_refs_are_required(self):
        for suffix, field in [('source', 'head'), ('target', 'base')]:
            self.git('update-ref', '-d', self.prefix + suffix)
            self.step('plan', self.prefix + suffix)
            self.git('update-ref', self.prefix + suffix, self.row[field])

    def test_unpinned_tree_must_exist_and_have_the_right_type(self):
        for suffix in ['candidate', 'tree']:
            self.git('update-ref', '-d', self.prefix + suffix)
        self.row['tree'] = 'a' * 40
        self.step('plan', self.row['tree'] + ' missing')
        self.row['tree'] = self.git('hash-object', '-w', '--stdin')
        self.step('plan', self.row['tree'] + ' blob')

    def test_unowned_candidate_is_checked_until_cleanup(self):
        self.row['status'] = 'closed'
        self.step('plan')
        self.step('create')
        obj = self.repo / 'objects' / self.merge[:2] / self.merge[2:]
        saved = obj.rename(self.root / 'candidate')
        for action in ['verify', 'cleanup', 'rollback']:
            self.step(action, 'missing')
        saved.rename(obj)
        self.step('cleanup')
        self.assertNotIn(self.merge, self.git('show-ref'))
        self.git('gc', '--prune=now')
        self.assertNotIn(self.merge, self.git('cat-file', '--batch-check', '--batch-all-objects'))
        self.step('cleanup')
        self.step('verify-clean')

    def test_interrupted_between_repositories(self):
        second = self.repo.with_name('second.git')
        shutil.copytree(self.repo, second)
        rows = [dict(schema=87, repositories=2, requests=2, revisions=2,
                     unmapped=0, unlinked_runs=0, running_jobs=0, legacy_run_refs=0),
                self.row, dict(self.row, repository=8, name='second', mr=33)]
        other = self.repo
        self.repo = second
        for name in ['source', 'tree', 'candidate', 'target']:
            sha = self.git('rev-parse', self.prefix + name)
            self.git('update-ref', 'refs/moonhub/mr/33/1/' + name, sha)
            self.git('update-ref', '-d', self.prefix + name, sha)
        self.repo = other
        subprocess.run([sys.executable, Path(__file__).with_name('pr-sha-refs.py'),
                        'plan', self.manifest, '--root', self.root],
                       input=''.join(json.dumps(r) + '\n' for r in rows),
                       capture_output=True, text=True, check=True)
        # Stop after the first repository's Git transaction in each phase.
        full = self.manifest.read_text()
        partial = json.loads(full)
        del partial['repositories'][str(second.resolve())]
        for action in ['create', 'cleanup']:
            self.manifest.write_text(json.dumps(partial))
            self.step(action)
            self.manifest.write_text(full)
            self.step(action)
        self.step('verify-clean')

    def test_ref_drift_blocks_cleanup_and_rollback(self):
        self.step('plan')
        self.step('create')
        self.git('update-ref', 'refs/pull/2/head', self.row['base'])
        for action in ['create', 'verify', 'cleanup', 'rollback']:
            self.step(action, 'unexpected refs')
        self.assertEqual(self.git('rev-parse', self.prefix + 'candidate'), self.merge)

    def test_external_ownership_survives_interruption_and_rollback(self):
        for suffix, sha in [('head', self.row['head']), ('merge', self.row['base'])]:
            self.git('update-ref', 'refs/pull/2/' + suffix, sha)
        original = self.git('show-ref')
        self.step('plan')
        lock = self.repo / 'refs/moonhub/current/2/tree.lock'
        lock.parent.mkdir(parents=True)
        lock.touch()
        self.step('create', 'create blocked by Git lock')
        self.assertEqual(self.git('show-ref'), original)
        lock.unlink()
        # Simulate a race after the lock scan, between archive and publication.
        migration = runpy.run_path(str(Path(__file__).with_name('pr-sha-refs.py')))
        real_git = migration['git']

        def racing_git(repo, *args, data=None):
            if args[0] == 'update-ref' and b'create refs/pull/' in data:
                lock.parent.mkdir(parents=True, exist_ok=True)
                lock.touch()
            return real_git(repo, *args, data=data)

        transition = migration['transition']
        with patch.dict(transition.__globals__, git=racing_git):
            with self.assertRaisesRegex(ValueError, 'cannot lock ref'):
                transition(json.loads(self.manifest.read_text()), 'create')
        self.assertNotIn(' refs/pull/', self.git('show-ref'))
        # Rollback from archived only needs the original and imported names.
        self.step('rollback')
        self.assertTrue(lock.exists())
        lock.unlink()
        self.assertEqual(self.git('show-ref'), original)
        for action in ['create', 'rollback', 'create', 'verify', 'cleanup', 'verify-clean']:
            self.step(action)
        self.git('gc', '--prune=now')
        self.step('verify-clean')
        for suffix, sha in [('head', self.row['head']), ('merge', self.row['base'])]:
            self.assertEqual(self.git('rev-parse', 'refs/moonhub/imported/pull/2/' + suffix), sha)
        self.assertEqual(self.git('rev-parse', 'refs/pull/2/merge'), self.merge)

    def test_archive_collision_and_dangling_symbolic_ref(self):
        self.git('symbolic-ref', 'refs/pull/1/head', 'refs/heads/missing')
        self.step('plan', 'symbolic ref')
        self.git('symbolic-ref', '--delete', 'refs/pull/1/head')
        self.git('update-ref', 'refs/moonhub/imported/pull/2/head', self.row['head'])
        self.step('plan', 'collision')
        self.assertFalse(self.manifest.exists())

    def test_reservations_are_classified_before_path_resolution(self):
        inventory = runpy.run_path(str(Path(__file__).with_name('pr-sha-refs.py')))['inventory']
        summary = dict(schema=87, repositories=2, requests=1, revisions=1,
                       unmapped=0, unlinked_runs=0, running_jobs=0, legacy_run_refs=0)
        reservation = dict(repository=8, owner='bob', name='demo', ready=False, mr=None,
                           version=None, job_kind='external', job_status='failed')

        def classify(**changes):
            return inventory(map(json.dumps, [summary, self.row, reservation | changes]), self.root)

        for status in ('pending', 'failed'):
            result = classify(job_status=status)
            self.assertEqual(result['summary']['skipped'], 1)
            self.assertEqual(result['summary']['migratable'], 1)
        for change in [dict(job_status='running'), dict(transfer=2), dict(request_count=1),
                       dict(ready=True, job_status='succeeded'), dict(job_status=None)]:
            with self.assertRaisesRegex(ValueError, 'bob/demo.git repository=8'):
                classify(**change)
        (self.root / 'bob/demo.git').mkdir(parents=True)
        with self.assertRaisesRegex(ValueError, 'interrupted publication'):
            classify()

    def test_invalid_candidate(self):
        self.git('update-ref', self.prefix + 'candidate', self.row['head'])
        self.step('plan', 'invalid candidate')

    def test_unrecorded_publication(self):
        self.git('update-ref', 'refs/moonhub/merges/32', self.merge)
        self.step('plan', 'reconcile publication')

    def test_wrong_run(self):
        self.row['linked_candidates'] = [self.row['head']]
        self.step('plan', 'check candidate mismatch')
        self.row['linked_candidates'] = [self.merge, self.row['head']]
        self.step('plan', 'check candidate mismatch')

    def test_stale_job(self):
        pending = dict(self.row, job='pending', job_version=1)
        for change in [dict(job_version=2), dict(result=self.merge), dict(draft=True),
                       dict(publishing_batch=True), dict(available=False)]:
            with self.subTest(change=change):
                self.row = pending | change
                self.step('plan', 'stale pending job')
                self.assertFalse(self.manifest.exists())
        self.row = pending
        self.step('plan')

    def test_missing_ancestor(self):
        self.row['ancestor'] = 'a' * 40
        self.step('plan', 'missing')

    def test_unavailable_comparison(self):
        self.row['available'] = False
        self.step('plan')
        self.step('create')
        self.assertNotIn('refs/pull/2/merge', self.git('show-ref'))

    def test_draft_retains_checked_candidate_only_in_archive(self):
        self.row.update(draft=True, linked_candidates=[self.merge])
        for action in ['plan', 'create', 'verify', 'cleanup', 'verify-clean']:
            self.step(action)
        self.git('gc', '--prune=now')
        self.step('verify-clean')
        self.assertEqual(self.git('rev-parse', 'refs/pull/2/head'), self.row['head'])
        self.assertNotIn('refs/pull/2/merge', self.git('show-ref'))
        self.assertEqual(self.git('rev-parse', 'refs/moonhub/archive/' + self.merge), self.merge)


if __name__ == '__main__':
    unittest.main()
