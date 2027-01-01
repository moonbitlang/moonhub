// Disposable browser fixtures only; never opens a development or deployed DB.
import assert from 'node:assert/strict';
import { spawn, execFileSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { setTimeout as delay } from 'node:timers/promises';
import { createTestDatabase, migrateTestDatabase, PostgresFixture } from '../../scripts/fixtures/postgres.cjs';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '../..');
const directory = mkdtempSync(join(tmpdir(), 'moonhub-browser-'));
const port = process.env.MOONHUB_BROWSER_PORT ?? '18092';
const repos = join(directory, 'repos');
const database = createTestDatabase();
let server;
function cleanup() { rmSync(directory, { recursive: true, force: true }); }
process.on('exit', cleanup);
for (const signal of ['SIGTERM', 'SIGINT']) {
  process.once(signal, () => {
    if (server && server.exitCode === null) server.kill('SIGTERM');
    else process.exit();
  });
}
try {
  mkdirSync(join(repos, 'alice'), { recursive: true });
  execFileSync('git', ['clone', '--bare', '--no-hardlinks', '--quiet',
    join(root, 'testdata/repos/alice/demo.git'), join(repos, 'alice/demo.git')]);
  const git = (args, input) => execFileSync('git', ['--git-dir', join(repos, 'alice/demo.git'),
    '-c', 'user.name=Browser fixture', '-c', 'user.email=browser@moonhub.invalid', ...args],
    { encoding: 'utf8', input }).trim();
  // Dedicated ref for deep paths; the default fixture stays intact for other tests.
  const blob = git(['rev-parse', 'master:README.md']);
  let tree = git(['mktree'], `100644 blob ${blob}\tmain.mbt\n`);
  for (const name of ['a-very-long-directory-name-for-narrow-mobile-navigation', 'src']) {
    tree = git(['mktree'], `040000 tree ${tree}\t${name}\n`);
  }
  const commit = git(['commit-tree', tree, '-p', 'master', '-m', 'Nested browser fixture']);
  git(['update-ref', 'refs/heads/feature/breadcrumbs', commit]);
  git(['update-ref', 'refs/heads/release', 'master']);
  git(['update-ref', 'refs/heads/feature/context', commit]);
  git(['update-ref', 'refs/tags/feature/context', 'master']);
  execFileSync('git', ['init', '--bare', '--initial-branch=master', '--quiet', join(repos, 'alice/empty.git')]);
  const diffTree = (value) => {
    const source = git(['hash-object', '-w', '--stdin'], value);
    const test = git(['hash-object', '-w', '--stdin'], 'test { assert_true(true) }\n');
    const api = git(['hash-object', '-w', '--stdin'], 'pub fn a() -> Int\n');
    return git(['mktree'], `100644 blob ${source}\tmain.mbt\n100644 blob ${test}\tmain_test.mbt\n100644 blob ${api}\tpkg.generated.mbti\n`);
  };
  const diffBase = git(['commit-tree', diffTree('fn a() { 1 }\n\n///|\nfn b() { 2 }\n'), '-p', 'master', '-m', 'MoonDiff base']);
  const diffHead = git(['commit-tree', diffTree('fn b() { 3 }\n\n///|\nfn a() { 1 }\n'), '-p', diffBase, '-m', 'MoonDiff reordered declarations']);
  git(['update-ref', 'refs/heads/moondiff-base', diffBase]);
  git(['update-ref', 'refs/heads/moondiff-feature', diffHead]);
  // Keep the review form independent of the structured diff test's open PR.
  git(['update-ref', 'refs/heads/review-feature', diffHead]);
  git(['update-ref', 'refs/heads/workspace-base', diffBase]);
  git(['update-ref', 'refs/heads/workspace-feature', diffHead]);
  const singleTree = (files) => git(['mktree'], Object.entries(files).map(([name, value]) =>
    `${name === 'metadata.txt' && value.startsWith('after') ? '100755' : '100644'} blob ${git(['hash-object', '-w', '--stdin'], value)}\t${JSON.stringify(name)}\n`).join(''));
  const wsBase = git(['commit-tree', singleTree({
    'notes.txt': '  header one\n\theader two\nline 3\nline 4\nline 5\n  old body\nline 7\n',
  }), '-p', 'master', '-m', 'Whitespace edit base']);
  const wsHead = git(['commit-tree', singleTree({
    'notes.txt': 'header one\n  header two  \nline 3\nline 4\nline 5\n    new body\nline 7\n',
  }), '-p', wsBase, '-m', 'Whitespace and body edits']);
  git(['update-ref', 'refs/heads/whitespace-edit-base', wsBase]);
  git(['update-ref', 'refs/heads/whitespace-edit-head', wsHead]);
  git(['update-ref', 'refs/heads/pending-review-base', wsBase]);
  git(['update-ref', 'refs/heads/pending-review-head', wsHead]);
  const groupedTree = version => {
    const api = name => singleTree({ 'pkg.generated.mbti': version, [name + '.mbt']: version });
    const core = git(['mktree'], `040000 tree ${api('calc_rat')}\tcalc_rat\n040000 tree ${api('compute')}\tcompute\n`);
    const files = singleTree(Object.fromEntries(Array.from({ length: 99 }, (_, i) => [`a-${i}.txt`, version])));
    return git(['mktree'], git(['ls-tree', files]) + `\n040000 tree ${core}\tcore\n`);
  };
  const groupedBase = git(['commit-tree', groupedTree('before'), '-p', 'master', '-m', 'Grouped base']);
  const groupedHead = git(['commit-tree', groupedTree('after'), '-p', groupedBase, '-m', 'Grouped files']);
  git(['update-ref', 'refs/heads/moondiff-tree', groupedHead]);
  const historyTree = (guide, child, flags) => {
    const notes = singleTree({ 'child.txt': child });
    const files = singleTree({ '说明 [1].txt': guide, '说明 1.txt': 'unchanged\n', 'flags.txt': flags });
    return git(['mktree'], git(['ls-tree', files]) + `\n040000 tree ${notes}\tnotes\n`);
  };
  const historyBase = git(['commit-tree', historyTree('before\n', 'before\n', 'before\n'),
    '-p', 'master', '-m', 'Add the history fixture files']);
  const historyTitle = 'Revise the <guide> "index" and document behavior for each supported workspace configuration';
  const historyGuide = git(['commit-tree', historyTree('after\n', 'before\n', 'before\n'),
    '-p', historyBase, '-m', historyTitle]);
  const historyNotes = git(['commit-tree', historyTree('after\n', 'after\n', 'before\n'),
    '-p', historyGuide, '-m', 'Update the nested guide']);
  const historyFinalTree = historyTree('after\n', 'after\n', 'after\n');
  const historyBlank = git(['commit-tree', historyFinalTree, '-p', historyNotes, '-m', '']);
  const historyHead = git(['commit-tree', historyFinalTree, '-p', historyBlank, '-m', 'Record an unrelated checkpoint']);
  git(['update-ref', 'refs/heads/file-history', historyHead]);
  git(['update-ref', 'refs/tags/file-history/notes', 'master']);
  git(['tag', '-m', 'Before file updates', 'file-history-before', historyBase]);
  const wideBlob = git(['hash-object', '-w', '--stdin'], 'Wide file fixture\n');
  const wideReadme = git(['hash-object', '-w', '--stdin'], '# Wide browse fixture\n');
  const wideTree = git(['mktree'], [
    `100644 blob ${wideReadme}\tREADME.md`,
    ...Array.from({ length: 2999 }, (_, i) =>
      `100644 blob ${wideBlob}\twide-${String(i + 1).padStart(4, '0')}.txt`),
    '',
  ].join('\n'));
  const wideHead = git(['commit-tree', wideTree, '-p', 'master', '-m', 'Add 3,000 browse entries']);
  git(['update-ref', 'refs/heads/wide-browse', wideHead]);
  const lineLinks = [
    '# Preview source links', '',
    '[Near source](#L2)', '',
    '[Distant source](#L180)', '',
    '[Source range](#L180-L183)', '',
    '[Back to top](#main-content)', '',
    ...Array.from({ length: 220 }, (_, i) => `Fixture source line ${i + 11}.`),
  ].join('\n') + '\n';
  const lineLinksCommit = git(['commit-tree', singleTree({ 'line-links.md': lineLinks }), '-p', 'master', '-m', 'Preview source line links']);
  git(['update-ref', 'refs/heads/preview-line-links', lineLinksCommit]);
  const reviewedTree = changed => {
    const child = singleTree({
      '中文 #100%+.txt': changed ? 'current content' : 'original content',
      [changed ? 'added.txt' : 'removed.txt']: changed ? 'added content' : 'deleted content',
      [changed ? 'renamed.txt' : 'old.txt']: 'moved content',
      'long.txt': 'x\n'.repeat(2001) + (changed ? 'after' : 'before'),
    });
    return git(['mktree'], `040000 tree ${child}\tsrc\n` + (changed ? `160000 commit ${diffBase}\tsubmodule\n` : ''));
  };
  const reviewedBase = git(['commit-tree', reviewedTree(false), '-p', 'master', '-m', 'Reviewed base']);
  const reviewedHead = git(['commit-tree', reviewedTree(true), '-p', reviewedBase, '-m', 'Reviewed source files']);
  git(['update-ref', 'refs/heads/reviewed-base', reviewedBase]);
  git(['update-ref', 'refs/heads/reviewed-files', reviewedHead]);
  const contextTree = changed => singleTree({
    'api_test.mbt': 'test "enabled" { assert_true(true) }\n' + (changed ? 'test "disabled" { assert_false(false) }\n' : ''),
    'settings.txt': Array.from({ length: 120 }, (_, i) => 'setting_' + (i + 1) + ' = ' + (changed && [12, 88].includes(i) ? 'on' : 'off')).join('\n') + '\n',
  });
  const first = git(['commit-tree', contextTree(false), '-m', 'Initialize settings']);
  const update = git(['commit-tree', contextTree(true), '-p', first, '-m', 'Enable settings for !1\n\n  Keep defaults for the remaining settings.\n  See #2 for details.\n\n' + 'This paragraph should wrap naturally on smaller screens while preserving the indentation and blank lines above.']);
  const merge = git(['commit-tree', contextTree(true), '-p', first, '-p', update, '-m', 'Merge settings updates']);
  for (const [name, sha] of [['settings-base', first], ['settings-update', update], ['settings-merge', merge]]) git(['update-ref', 'refs/heads/' + name, sha]);
  const stable = 'fn stable() -> Int { 1 }\n';
  const singleBase = git(['commit-tree', singleTree({
    'deleted.mbt': 'fn removed_file() -> Int { 42 }\n',
    'deleted.txt': 'removed text\n\nlast removed line\n',
    'declarations.mbt': stable + '\n///|\nstruct Removed {\n  value : Int\n}\n',
    'metadata.txt': 'before\r\n',
  }), '-p', 'master', '-m', 'One-sided diff base']);
  const singleFiles = {
    'added.mbt': 'fn added_file() -> Int { 7 }\n\n///|\nfn another() -> String { "hello" }\n',
    'added.txt': 'added text\n\n' + 'long '.repeat(100) + '\n',
    'empty-added.txt': '',
    'blank-added.txt': '\n',
    'added_test.mbt': 'test { assert_true(true) }\n',
    'declarations.mbt': stable + '\n///|\nenum Added {\n  Ready\n}\n',
    'metadata.txt': 'after\nlast line',
  };
  const singleHead = git(['commit-tree', singleTree(singleFiles), '-p', singleBase, '-m', 'MoonDiff single-sided files and declarations']);
  const { 'empty-added.txt': emptyFile, ...withoutEmpty } = singleFiles;
  const emptyDeleted = git(['commit-tree', singleTree(withoutEmpty), '-p', singleHead, '-m', 'MoonDiff deleted empty file']);
  git(['update-ref', 'refs/heads/moondiff-empty-delete', emptyDeleted]);
  git(['update-ref', 'refs/heads/moondiff-single-base', singleBase]);
  git(['update-ref', 'refs/heads/moondiff-single', singleHead]);
  const syntaxFiles = {
    'sample.js': '// after comment\nconst message = "after";\n',
    'sample.ts': '// after comment\nconst message: string = "after";\n',
    'sample.tsx': '// after comment\nconst view = <div title="after">after</div>;\n',
    'sample.json': '{"message": "after", "enabled": true}\n',
    'sample.yaml': '# after comment\nmessage: "after"\nenabled: true\n',
    'sample.py': '# after comment\ndef greet():\n    return "after"\n',
    'sample.sh': '# after comment\nif true; then\n  echo "after"\nfi\n',
    'sample.mbt': '// after comment\nfn greet() -> String { "after" }\n',
    'sample.mbti': '// after comment\npub fn greet_after() -> String\n',
    'sample.mbtx': '// after comment\nfn greet_script() -> String { "after" }\n',
    'sample.unknown': '// after comment\nconst message = "after";\n',
    'sample.txt': '// after comment\nconst message = "after";\n',
    'another.js': '// after comment\nconst message = "after";\n',
  };
  const syntaxBase = git(['commit-tree', singleTree(Object.fromEntries(Object.entries(syntaxFiles).map(([name, text]) => [name, text.replaceAll('after', 'before')]))), '-p', 'master', '-m', 'Syntax highlighting base']);
  const syntaxHead = git(['commit-tree', singleTree(syntaxFiles), '-p', syntaxBase, '-m', 'Syntax highlighting languages']);
  git(['update-ref', 'refs/heads/moondiff-syntax', syntaxHead]);
  const pagedOld = Object.fromEntries(Array.from({ length: 105 }, (_, i) => [`a-${100 + i}.txt`, 'before\n']));
  const pagedNew = Object.fromEntries(Array.from({ length: 105 }, (_, i) => [`a-${100 + i}.txt`, 'after\n']));
  const moved = 'moved source\nline two\nline three\nline four\nline five\nline six\n';
  const pagedBase = git(['commit-tree', singleTree({ ...pagedOld, 'z-delete.txt': 'removed\n', 'z-old.txt': moved }), '-p', 'master', '-m', 'Paged browser base']);
  const validTree = singleTree({ ...pagedNew, 'z-add.txt': 'added source\n', 'z-new.txt': moved.replace('moved', 'changed'), '"bad-\\xff"': 'valid escape-like name\n' });
  const invalidBlob = git(['hash-object', '-w', '--stdin'], 'invalid path source\n');
  const validEntries = execFileSync('git', ['--git-dir', join(repos, 'alice/demo.git'), 'ls-tree', '-z', validTree]);
  const invalidEntries = Buffer.concat([0xff, 0xfe].map(byte => Buffer.concat([Buffer.from(`100644 blob ${invalidBlob}\tbad-`), Buffer.from([byte, 0])])));
  const pagedTree = git(['mktree', '-z'], Buffer.concat([validEntries, invalidEntries]));
  const pagedHead = git(['commit-tree', pagedTree, '-p', pagedBase, '-m', 'Paged browser changes']);
  git(['update-ref', 'refs/heads/moondiff-paged-base', pagedBase]);
  git(['update-ref', 'refs/heads/moondiff-paged', pagedHead]);
  const longLineSource = (version) => '///|\nfn greeting(name : String) -> String {\n' +
    `  let message = "${`${version} long message `.repeat(20)}END-${version}"\n` +
    '  message + name\n}\n';
  const longLineBase = git(['commit-tree', singleTree({
    'long-lines.mbt': longLineSource('before'),
    'ignored.mbt': '///|\n// before comment\nfn value() -> Int { 1 }\n',
    'settings.txt': 'server\nport = 8080\nhost = localhost\nlogging\nlevel = debug\nformat = text\ntrace = true\nend\n',
    'shifted.txt': 'shared header\nremove me\nshared middle\nshared tail\n',
  }), '-p', 'master', '-m', 'Long lines base']);
  const longLineHead = git(['commit-tree', singleTree({
    'long-lines.mbt': longLineSource('after'),
    'ignored.mbt': '///|\n// after comment\nfn value() -> Int { 2 }\n',
    'settings.txt': 'server\nport = 443\nhost = example.org\ntls = true\nlogging\nlevel = info\nformat = json\nend\n',
    'shifted.txt': 'shared header\ninsert one\ninsert two\nshared middle\nshared tail\n',
  }), '-p', longLineBase, '-m', 'MoonDiff two-sided long lines']);
  git(['update-ref', 'refs/heads/moondiff-long-lines', longLineHead]);
  // Separated edits in each declaration and in plain text. Different
  // natural line widths catch per-row clamping instead of shared translation.
  const scrollDeclaration = (name, version) => `///|\nfn ${name}() -> String {\n` +
    Array.from({ length: 24 }, (_, i) => `  let value${i} = "${[0, 1, 20].includes(i) ? `${version} ${'long code '.repeat(i === 1 ? 25 : 12)}END-${i}` : `stable-${i}`}"\n`).join('') +
    '  value0\n}\n';
  const scrollFiles = version => ({
    'grouped.mbt': scrollDeclaration('first', version) + '\n' + scrollDeclaration('second', version),
    'groups.txt': Array.from({ length: 31 }, (_, i) => [1, 26].includes(i) ? `${version} ${'plain text '.repeat(30)}END-${i}\n` : `stable text ${i}\n`).join(''),
    'new-only.txt': version === 'before' ? 'a\n' : 'after '.repeat(90) + '\n',
    'old-only.txt': version === 'after' ? 'b\n' : 'before '.repeat(90) + '\n',
    'short.txt': version === 'after' ? 'b\n' : 'a\n',
  });
  const scrollBase = git(['commit-tree', singleTree(scrollFiles('before')), '-p', 'master', '-m', 'Block scroll base']);
  const scrollHead = git(['commit-tree', singleTree(scrollFiles('after')), '-p', scrollBase, '-m', 'MoonDiff block scrolling']);
  git(['update-ref', 'refs/heads/moondiff-scroll-base', scrollBase]);
  git(['update-ref', 'refs/heads/moondiff-scroll', scrollHead]);
  git(['update-ref', 'refs/heads/moondiff-scroll-same-title', scrollHead]);
  git(['update-ref', 'refs/heads/review-expanded-context', scrollHead]);
  const pathTree = version => singleTree({
    'a-long-filename-that-wraps-across-several-lines-in-the-mobile-diff-workspace.txt': `one\ntwo\nthree\n${version}\nfive\nsix\nseven\n`,
    'b.txt': `first\nsecond\nthird\n${version}\nlast\n`,
    [`c-${version}-renaming-a-file-with-a-long-descriptive-name.txt`]: moved.replace('four', version),
    // Keep the last navigation target clear of the bottom scroll limit.
    'tail.txt': `${version}\n`.repeat(60),
  });
  const pathBase = git(['commit-tree', pathTree('before'), '-p', 'master', '-m', 'Long path base']);
  const pathHead = git(['commit-tree', pathTree('after'), '-p', pathBase, '-m', 'Wrapped diff paths']);
  git(['update-ref', 'refs/heads/moondiff-paths', pathHead]);
  const reviewSource = (version) => '///|\nfn review() -> Int {\n' +
    Array.from({ length: 135 }, (_, i) => `  let value${i} = ${i + version}\n`).join('') + '  value134\n}\n';
  const reviewBase = git(['commit-tree', singleTree({ 'main.mbt': reviewSource(0), 'other.txt': 'before\n' }), '-p', 'master', '-m', 'Inline review base']);
  const reviewHead = git(['commit-tree', singleTree({ 'main.mbt': reviewSource(1), 'other.txt': 'after\n' }), '-p', reviewBase, '-m', 'Inline review long file']);
  git(['update-ref', 'refs/heads/moondiff-review-base', reviewBase]);
  git(['update-ref', 'refs/heads/moondiff-review', reviewHead]);
  git(['update-ref', 'refs/heads/workspace-review-base', reviewBase]);
  git(['update-ref', 'refs/heads/workspace-review', reviewHead]);
  git(['update-ref', 'refs/heads/inline-cards', reviewHead]);
  // Fixed UTC committer dates and escaped bodies exercise the PR history UI.
  const uxBaseFiles = { 'main.mbt': '///|\nfn greeting() -> String { "Hello" }\n', 'removed.txt': 'Legacy notes\n', 'old-guide.txt': 'Guide content\nline two\nline three\n' };
  const uxBase = git(['commit-tree', singleTree(uxBaseFiles), '-p', 'master', '-m', 'PR UX base']);
  let uxParent = uxBase;
  const uxFiles = { ...uxBaseFiles };
  for (const [index, subject, body, date] of [
    [0, 'Add a welcoming greeting and useful helpers', 'Explain the greeting behavior.\n\nSafe text: <script> & \"quoted\".\n', '1795996799 -0800'],
    [1, 'Organize the review guide and remove legacy notes', 'Keep the guide available under its new name.\n', '1795996800 +0800'],
    [2, 'Polish the greeting for the next release', '', '1796083200 +0000'],
  ]) {
    if (index === 0) { uxFiles['main.mbt'] = '///|\nfn greeting() -> String { "Welcome to MoonHub" }\n'; uxFiles['helpers.mbt'] = '///|\nfn ready() -> Bool { true }\n'; }
    if (index === 1) { delete uxFiles['removed.txt']; uxFiles['guide.txt'] = uxFiles['old-guide.txt']; delete uxFiles['old-guide.txt']; }
    if (index === 2) uxFiles['main.mbt'] = '///|\nfn greeting() -> String {\n  "Welcome to MoonHub!"\n}\n';
    const raw = `tree ${singleTree(uxFiles)}\nparent ${uxParent}\nauthor Alex Chen <alex@example.invalid> 946684800 +0900\ncommitter Browser fixture <browser@moonhub.invalid> ${date}\n\n${subject}\n\n${body}`;
    uxParent = git(['hash-object', '-t', 'commit', '-w', '--stdin'], raw);
  }
  git(['update-ref', 'refs/heads/pr-ux-base', uxBase]);
  git(['update-ref', 'refs/heads/pr-ux-checks-base', uxBase]);
  for (const name of [
    'pr-ux-feature', 'pr-ux-files', 'pr-ux-review', 'pr-ux-stale', 'pr-ux-inline', 'pr-ux-checks',
    'pr-ux-inline-missing-file-enhanced', 'pr-ux-inline-missing-file-native', 'pr-ux-inline-missing-file-native-without-draft-storage',
    'review-viewed-navigation', 'review-viewed-navigation-error',
  ]) git(['update-ref', `refs/heads/${name}`, uxParent]);
  const previewSchemaJson = [
    '{',
    '  "$schema": "https://json-schema.org/draft/2020-12/schema",',
    '  "title": "Example",',
    '  "type": "object",',
    '  "properties": {',
    '    "id": { "type": "integer" },',
    '    "name": { "type": "string" },',
    '    "enabled": { "type": "boolean" },',
    '    "tags": {',
    '      "type": "array",',
    '      "items": { "type": "string" }',
    '    }',
    '  }',
    '}',
  ].join('\n') + '\n';
  const codegenTree = singleTree({ 'example.schema.json': previewSchemaJson });
  const previewRootTree = git(['mktree'], `040000 tree ${codegenTree}\tcodegen\n`);
  const previewCommit = git(['commit-tree', previewRootTree, '-p', 'master', '-m', 'Add codegen schema fixture']);
  git(['update-ref', 'refs/heads/file-preview-stability', previewCommit]);
  execFileSync('git', ['clone', '--bare', '--no-hardlinks', '--quiet', join(repos, 'alice/demo.git'), join(repos, 'alice/public.git')]);
  execFileSync('git', ['clone', '--bare', '--no-hardlinks', '--quiet', join(root, 'testdata/repos/alice/demo.git'), join(repos, 'alice/many-refs.git')]);
  execFileSync('git', ['clone', '--bare', '--no-hardlinks', '--quiet', join(root, 'testdata/repos/alice/demo.git'), join(repos, 'alice/retention-fixture.git')]);
  const retentionGit = (args, input) => execFileSync('git', ['--git-dir', join(repos, 'alice/retention-fixture.git'), ...args], { encoding: 'utf8', input }).trim();
  const retentionHead = retentionGit(['rev-parse', 'master']);
  for (const [suffix, payload] of [['old90', 'archive-90-days'], ['mid12', 'archive-12-days'], ['new2', 'archive-2-days']]) {
    const archiveBlob = retentionGit(['hash-object', '-w', '--stdin'], payload);
    retentionGit(['update-ref', `refs/moonhub/pipelines/${suffix}`, retentionHead]);
    retentionGit(['update-ref', `refs/moonhub/source-archives/${suffix}`, archiveBlob]);
  }
  const manyRefsHead = execFileSync('git', ['--git-dir', join(repos, 'alice/many-refs.git'), 'rev-parse', 'master'], { encoding: 'utf8' }).trim();
  const manyRefUpdates = Array.from({ length: 140 }, (_, i) => `create refs/tags/release-${String(i + 1).padStart(3, '0')} ${manyRefsHead}\n`).join('');
  execFileSync('git', ['--git-dir', join(repos, 'alice/many-refs.git'), 'update-ref', '--stdin'], { input: manyRefUpdates });
  execFileSync('git', ['--git-dir', join(repos, 'alice/many-refs.git'), 'pack-refs', '--all']);
  const binary = join(root, '_build/native/debug/build/hackwaly/moonhub_server/moonhub_server.exe');
  migrateTestDatabase(binary, database);
  server = spawn(binary, [repos,
    '--assets', join(root, 'assets'), '--host', '127.0.0.1', '--port', port,
    '--root-user', 'browser-root', '--root-password', 'browser-test-password'], {
    cwd: directory, env: { ...process.env, MOONHUB_DIFF_WORKER: join(root, '_build/native/debug/build/hackwaly/moonhub_server/cmd/moonhub-diff-worker/moonhub-diff-worker.exe'), MOONHUB_POSTGRES_CONFIG: database, MAIL_OUTBOX_DIR: join(directory, 'mail'), MOONHUB_SSH_PUBLIC_URL: 'ssh://git@ssh.example.test:2222', MOONHUB_GIT_HTTPS_ORIGIN: 'https://git.example.test' },
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  server.stdout.pipe(process.stderr);
  server.stderr.pipe(process.stderr);
  server.on('error', error => { console.error(error); process.exit(1); });
  server.on('exit', code => process.exit(code ?? 0));
  let ready = false;
  for (let attempt = 0; attempt < 200; attempt++) {
    try {
      const response = await fetch(`http://127.0.0.1:${port}/-/login`);
      await response.body?.cancel();
      if (response.ok) { ready = true; break; }
    } catch { /* Native server is still initializing. */ }
    await delay(100);
  }
  if (!ready) throw new Error('Browser fixture server did not start.');
  const db = new PostgresFixture(database);
  function seedBrowserData() {
    // Reuse the freshly generated bootstrap hash; tests log in via the real route.
    const { password_hash } = db.query('SELECT password_hash FROM invitation WHERE kind = $1', ['root']).rows[0];
    db.query('INSERT INTO "user" (name_key, display_name, password_hash, is_site_admin) VALUES ($1, $2, $3, TRUE)', ['alice', 'Alice', password_hash]);
    db.query('INSERT INTO "user" (name_key, display_name, password_hash) VALUES ($1, $2, $3)', ['outsider', 'Outside user', password_hash]);
    db.query(`INSERT INTO namespace (name_key, kind, user_id) VALUES ('alice', 'user', 1);
      INSERT INTO repository (namespace_id, name, visibility, default_branch) VALUES (1, 'demo', 'private', 'master'), (1, 'public', 'public', 'master'), (1, 'empty', 'private', 'master'), (1, 'many-refs', 'private', 'master'), (1, 'retention-fixture', 'private', 'master');`);
    db.query(`INSERT INTO issue (repository_id, number, author_id, title) VALUES (2, 1, 1, 'Public issue');
      INSERT INTO merge_request (repository_id, number, author_id, title, source_branch, target_branch, draft) VALUES
        (2, 1, 1, 'Public pull request', 'feature/breadcrumbs', 'master', FALSE),
        (2, 2, 1, 'Public draft pull request', 'feature/context', 'master', TRUE);`);
    db.query('INSERT INTO repository_variable (repository_id, name, value, updated_at) VALUES (1, $1, $2, $3)', ['REGION', 'eu-west-1\n  <region> & edge\n' + 'x'.repeat(256), '2026-11-19 12:00:00']);
    db.query("INSERT INTO branch_rule(repository_id, branch, allow_self_approval) VALUES(1, 'pr-ux-base', TRUE)");
    db.query("INSERT INTO branch_rule(repository_id, branch, required_approvals, allow_self_approval) VALUES(1, 'pr-ux-checks-base', 0, TRUE); INSERT INTO branch_required_check(repository_id, branch, workflow_path) VALUES(1, 'pr-ux-checks-base', '.github/workflows/review-check.yml')");
    const head = git(['rev-parse', 'refs/heads/master']);
    // The view's CHECK OPTION rejects stale snapshot versions at fixture startup.
    const insertRun = `INSERT INTO pipeline_current_run
      (repository_id, number, requested_by_user_id, workflow_path, workflow_name, source_branch,
       commit_sha, source_ref, definition_version, workflow_source, definition_json, status, conclusion)
      VALUES (1, $1, 1, $2, $3, 'master', $4, $5, 10, '', $6, 'completed', $7)`;
    const reportDefinition = {
      id: 'report', name: 'Build report', needs: [], runs_on: ['self-hosted'], timeout_minutes: 60,
      continue_on_error: '', context_prefix: '', deployment_environment: '', deployment_url: '',
      reports: true, condition: '', outputs: {}, runner_group: '',
      permissions: {
        contents: 'SourceOnly', actions_read: false, pull_requests_write: false,
        checks_write: false, id_token_write: false,
      },
      matrix: {}, strategy: {}, matrix_group: '', fail_fast: true, max_parallel: 0,
      steps: ['first', 'second'].map(id => ({
        id, name: id, kind: ['Run', { run: 'echo report', shell: '', working_directory: '.' }],
        settings: { bindings: {} },
      })),
    };
    for (const [number, file, name, conclusion] of [[1, 'build', 'Build and package', 'success'], [2, 'lint', 'Lint', 'failure']]) {
      db.query(insertRun, [number, `.github/workflows/${file}.yml`, name, head,
        `refs/moonhub/pipelines/browser-${number}`, JSON.stringify({ name, run_name: '', jobs: number === 1 ? [reportDefinition] : [] }), conclusion]);
    }
    const reportJob = db.query("INSERT INTO pipeline_job(run_id,job_key,ordinal,status,conclusion) VALUES(1,'report',0,'completed','success') RETURNING id").rows[0].id;
    const reportAttempt = db.query("INSERT INTO pipeline_job_attempt(job_id,number,status,conclusion,finished_at) VALUES($1,1,'completed','success',to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')) RETURNING id", [reportJob]).rows[0].id;
    for (const [ordinal, step] of ['first', 'second'].entries()) db.query("INSERT INTO pipeline_step(attempt_id,step_id,ordinal,state,exit_code) VALUES($1,$2,$3,'success',0)", [reportAttempt,step,ordinal]);
    const report = {revision:1,truncated:false,entries:[
      {step_id:'first',summary:'## First summary\n<script>globalThis.reportUnsafe=true</script>\n[unsafe](javascript:alert)',annotations:[{severity:'error',message:'<img src=x onerror=alert(1)>',title:'Compiler diagnostic',file:'src/main.mbt',line:12,end_line:14,column:2,end_column:5}]},
      {step_id:'second',summary:'## Second summary\nAll done',annotations:[{severity:'notice',message:'completed successfully',title:'',file:'',line:0,end_line:0,column:0,end_column:0}]}
    ]};
    db.query('INSERT INTO pipeline_attempt_report(attempt_id,revision,payload_hash,content_json) VALUES($1,1,$2,$3)', [reportAttempt,'browser-fixture',JSON.stringify(report)]);
    for (const [number, suffix, daysAgo, logText] of [
      [1, 'old90', 90, 'old 90-day log line\n'.repeat(20)],
      [2, 'mid12', 12, 'mid 12-day log line\n'.repeat(20)],
      [3, 'new2', 2, 'new 2-day log line\n'.repeat(20)],
    ]) {
      const ts = db.query(`SELECT to_char((clock_timestamp() AT TIME ZONE 'UTC') - ($1::bigint * interval '1 day'), 'YYYY-MM-DD HH24:MI:SS') AS ts`, [daysAgo]).rows[0].ts;
      const runId = db.query(
        `INSERT INTO pipeline_current_run
          (repository_id, number, requested_by_user_id, workflow_path, workflow_name, source_branch,
           commit_sha, source_ref, definition_version, workflow_source, definition_json, status, conclusion, created_at, updated_at, finished_at_ms)
         VALUES (5, $1, 1, '.github/workflows/build.yml', 'Build', 'master', $2, $3, 10, '', '{"name":"Build","run_name":"","jobs":[]}', 'completed', 'success', $4, $4, 1700000000000)
         RETURNING id`,
        [number, retentionHead, `refs/moonhub/pipelines/${suffix}`, ts],
      ).rows[0].id;
      const jobId = db.query("INSERT INTO pipeline_job(run_id,job_key,ordinal,status,conclusion) VALUES($1,'build',0,'completed','success') RETURNING id", [runId]).rows[0].id;
      const attemptId = db.query(
        "INSERT INTO pipeline_job_attempt(job_id,number,status,conclusion,created_at,finished_at,log_sequence,log_bytes) VALUES($1,1,'completed','success',$2,$2,1,$3) RETURNING id",
        [jobId, ts, Buffer.byteLength(logText)],
      ).rows[0].id;
      db.query("INSERT INTO pipeline_log_chunk(attempt_id,sequence,step_id,stream,content,payload_hash) VALUES($1,1,'build','stdout',$2,'ret-hash')", [attemptId, logText]);
    }
    const oauthCallbackPort = process.env.MOONHUB_OAUTH_CALLBACK_PORT ?? '18093';
    db.query(
      `INSERT INTO oauth_client (client_id, name, client_type, client_secret_hash, allowed_grants, max_scopes, redirect_uris, enabled)
       VALUES ($1, $2, 'public', NULL, 'authorization_code', 'openid,profile,teams:read', $3, TRUE)`,
      ['browser-oauth-client', 'Browser OAuth App', `http://127.0.0.1:${oauthCallbackPort}/callback`],
    );
  }
  try {
    db.seedNumberedRows(seedBrowserData);
    for (const [table, expected] of [
      ['issue_counter', [[2, 1]]],
      ['merge_request_counter', [[2, 2]]],
      ['pipeline_run_counter', [[1, 2], [5, 3]]],
      ['run_attempt_counter', [[1, 1], [2, 1], [3, 1], [4, 1], [5, 1]]],
      ['job_attempt_counter', [[1, 1], [2, 1], [3, 1], [4, 1]]],
    ]) {
      const { rows } = db.query(`SELECT scope_id, last_number FROM ${table} ORDER BY scope_id`);
      assert.deepEqual(rows.map(row => [Number(row.scope_id), Number(row.last_number)]), expected, table);
    }
  } finally { db.close(); }
  console.log('MoonHub browser fixture ready');
} catch (error) {
  console.error(error);
  server?.kill('SIGTERM');
  process.exitCode = 1;
}
