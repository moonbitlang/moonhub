"""Audit the old pull request protocol, including untracked worktree sources."""

import argparse
import collections
import hashlib
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
UPGRADE, LEGACY, OTHER, BLOCK = 'upgrade input', 'legacy link', 'non-code version', 'residual dependency'

# These SQL files either install the frozen v87 input or convert it to v88.
INPUTS = set("""
db/postgres/schema.sql db/postgres/time.sql db/postgres/objects.sql
db/postgres/migrate-87-to-88.sql db/postgres/preflight-87-to-88.sql
db/postgres/sha-comparisons.sql db/postgres/sha-history.sql db/postgres/sha-checks.sql
moonhub_server/database/native_schema_wbtest.mbt
moonhub_server/database/test_support/collaboration.mbt
moonhub_server/gitops/git_wbtest.mbt
scripts/pr-sha-refs.py scripts/pr-sha-refs-test.py scripts/pr-sha-rehearsal.py
scripts/fixtures/pr-sha-benchmark.cjs docs/pr-sha-performance.md
""".split())
DEPLOYMENTS = set("""
moonhub_server/database/runtime/deployment.mbt moonhub_server/database/runtime/pkg.generated.mbti
moonhub_server/pipeline/runtime/deployment.mbt deploy/runner_release.py
docs/repository-variables.md docs/cli.md scripts/check-mooncakes-skill-version.cjs
moonhub_runner_runtime/runner/platform/native.c
""".split())
# Match everywhere, including embedded SQL, hidden tracked files and documentation.
IDENTITY = re.compile(
    r'(?P<table>merge_revision)|(?P<column>current[_-]?version)|'
    r'(?P<type>revision[_-]?version)|(?P<property>\b(?:mr|revision|merge_request|pull_request)\s*'
    r"""(?:\??\.\s*version\b|\[\s*["']version["']\s*\]))|"""
    r'(?P<ref>refs/(?:moonhub/mr|merge[-_]requests|mr)\b)|(?P<flag>--version(?![\w-]))', re.I)
# Include fields and their consumers, including unquoted JS payloads and CLI option declarations.
BROWSER = re.compile(r'\w*version\b', re.I)
FIELD = re.compile(r'\bversion\b|\b(?:mr|pr|code|head|base|anchor|legacy|reject_code)[_-]?version\b', re.I)
FORM = re.compile(r'''(?:[?&]|name\s*=\s*\\?["']?|data-)(?:\w+[-_])?version\b|["']version=''',
                  re.I)
PAYLOAD = re.compile(FORM.pattern + r'''|\bversion\s*["']?\s*:(?!:)|["']version["']''', re.I)


def classify(path, line, kind):
    if kind in ('table', 'column', 'ref') and path in INPUTS:
        return UPGRADE
    if kind == 'column' and path in DEPLOYMENTS:
        return OTHER
    if kind == 'flag':
        if re.search(r"""['"]mr['"],\s*['"](?:merge|list)['"].*--version""", line):
            return UPGRADE
        return OTHER
    if kind in ('form', 'browser', 'client'):
        if path in INPUTS or "'version' in mr" in line:
            return UPGRADE
        if path.endswith(('native/api_wbtest.mbt', 'native/self_approval_wbtest.mbt',
                          'v1/requests_test.mbt')) and '"version"' in line:
            return UPGRADE
        if path.endswith('mcp_wbtest.mbt') and '"version": Json("1")' in line:
            return UPGRADE
        if path == 'js/src/page-shell.ts' or 'query.get("version")' in line:
            return LEGACY
        if path.endswith('review_ranges.mbt') and ('"version"' in line or '(version)' in line):
            return LEGACY
        if path.endswith('merge_routes.mbt') and ('key != "version"' in line or '|| req.query().has("activity")' in line):
            return LEGACY
        if path.endswith('merge_routes.mbt') and line == 'req.query().has("version") ||':
            return UPGRADE
        if path.endswith('merge_targets_wbtest.mbt') and line.startswith('reject(') and re.search(r'[?&]version=1', line):
            return UPGRADE
        if path.endswith(('merge_requests_wbtest.mbt', 'merge_commits_wbtest.mbt')) and re.search(r'[?&]version=1', line):
            return LEGACY
        if kind == 'client' and path.endswith('merge_store.mbt') and 'legacy_range' in line:
            return LEGACY
        if any(x in line for x in ('obsolete', 'reject_code_version', '["version", ..T::fields()]', 'form.contains("version")',
                                   '!req.query().has("version")', 'mr-version', 'Upgrade your client.',
                                   'key == "version"', 'assert_false(html.contains("name=', 'input[name=version]',
                                   'tool.decode({ "version"', '"body": "Reply", "version"', "version: '2' }, 400")):
            return UPGRADE
        return OTHER
    return BLOCK


def scan(path, source):
    # Cross-feature tests in web/ exercise both rendered forms and API payloads.
    if (path.startswith(('js/src/', 'js/tests/', 'moonhub_server/web/views/'))
            or re.fullmatch(r'moonhub_server/web/[^/]+_wbtest\.mbt', path)):
        kind, pattern = 'browser', BROWSER
    elif path.endswith(('.js', '.cjs', '.mjs', '.ts', '.tsx')):
        kind, pattern = 'form', PAYLOAD
    elif path.startswith(('moonhub_server/web/api/', 'moonhub_server/web/mcp/',
                          'moonhub_server/web/testkit/http/',
                          'moonhub_server/collaboration/', 'moonhub_server/database/collaboration/',
                          'moonhub_server/web/commands/', 'moonhub_api/v1/', 'moonhub/cli/')):
        kind, pattern = 'client', FIELD
    else:
        kind, pattern = 'form', FORM
    for n, line in enumerate(source.splitlines(), 1):
        specific = list(IDENTITY.finditer(line))
        for match in specific:
            yield n, match.start() + 1, match.lastgroup, line.strip()
        for match in pattern.finditer(line):
            if not any(m.start() < match.end() and m.end() > match.start() for m in specific):
                yield n, match.start() + 1, kind, line.strip()


def inventory():
    files = subprocess.check_output(['git', 'ls-files', '-z', '--cached', '--others',
                                     '--exclude-standard'], cwd=ROOT).decode().split('\0')
    for path in sorted(set(files) - {'', 'scripts/pr-sha-audit.py', 'docs/pr-sha-audit.md'}):
        p = ROOT / path
        if p.is_symlink() or not p.is_file():
            continue
        raw = p.read_bytes()
        if b'\0' not in raw:
            for n, col, kind, line in scan(path, raw.decode(errors='replace')):
                yield path, n, col, kind, line


# Fingerprint the reviewed contexts, including multiplicity. Line numbers are
# intentionally omitted, so moving a block does not invalidate its review.
REVIEWED = {
    'browser': 'f89d195cbf17a3ceb835395f',
    'client': '5a844b11292222ffebe9c8f3',
    'column': '4862e55f4f4571f0f1d622cd',
    'flag': '8df8cb2704ac972940a8ce2e',
    'form': '458a35ffd63e620e1a63116b',
    'ref': '8218ecb39b427cbe66dd24d9',
    'table': 'c51b7726182131b9636af5d2',
}


def fingerprints(rows):
    groups = collections.defaultdict(list)
    for path, _, _, kind, line in rows:
        category = classify(path, line, kind)
        groups[kind].append(f'{path}\0{category}\0{line}')
    return {kind: hashlib.sha256('\n'.join(sorted(lines)).encode()).hexdigest()[:24]
            for kind, lines in groups.items()}


def check_detection():
    for path, line in [
        ('moonhub_server/database/collaboration/merge_store.mbt', 'JOIN merge_revision r'),
        ('moonhub_server/collaboration/merge_store.mbt', 'mr.version'),
        ('moonhub_server/web/views/merge_requests/discussions.mbt', '<input name="version">'),
        ('moonhub_server/web/mr_discussions_wbtest.mbt', 'Some({ "version": "1" })'),
        ('moonhub_server/web/mcp/tools.mbt', 'required("version", Version)'),
        ('moonhub/cli/merge_requests.mbt', 'mr merge 12 --version 3'),
        ('js/src/page-shell.ts', "form.set('version', revision.version)"),
        ('scripts/editor-preview.cjs', "await form(mr + '/review', { version: '1' })"),
        ('scripts/mirrors-smoke.cjs', "await form('/merge-requests/1/merge', {version: 1})"),
        ('scripts/easymde-smoke.cjs', "page.goto(mr + '?tab=changes&version=1')"),
        ('scripts/docker-smoke.sh', "queue_form detail merge 'version=1'"),
        ('untracked.mbt', 'refs/moonhub/mr/1/2/tree'),
    ]:
        hits = [(path, *row) for row in scan(path, line)]
        if not hits or fingerprints(hits + hits) == fingerprints(hits):
            raise ValueError(f'unchecked old protocol in {path}')


def main():
    args = argparse.ArgumentParser(description=__doc__)
    args.add_argument('--list', action='store_true', help='print every hit and its source line')
    options = args.parse_args()
    check_detection()
    rows = list(inventory())
    counts = collections.Counter()
    for path, n, col, kind, line in rows:
        category = classify(path, line, kind)
        counts[category] += 1
        if options.list or category == BLOCK:
            print(f'{path}:{n}:{col}\t{kind}\t{category}\t{line}')
    for category in (UPGRADE, LEGACY, OTHER, BLOCK):
        print(f'{category}: {counts[category]}')
    current = fingerprints(rows)
    for kind in sorted(REVIEWED.keys() | current.keys()):
        if current.get(kind) != REVIEWED.get(kind):
            print(f'Review {kind} with --list before updating its fingerprint: {current.get(kind)}',
                  file=sys.stderr)
    return int(current != REVIEWED or counts[BLOCK] > 0)


if __name__ == '__main__':
    sys.exit(main())
