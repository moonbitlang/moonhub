#!/usr/bin/env python3
"""Verify production Web and ASG controller image provenance."""
import argparse
import hashlib
import json
import os
import subprocess
import sys
import tempfile


def build_arguments():
    return {
        'MOONBIT_VERSION': os.environ.get('MOONBIT_VERSION') or '1.0.0-rc3+59b6157b9',
        'MOONHUB_USE_CN_MIRRORS': os.environ.get('MOONHUB_USE_CN_MIRRORS') or '0',
    }


def fingerprint(arguments=None):
    value = build_arguments() if arguments is None else arguments
    return hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()


def inspect(image):
    output = subprocess.check_output(['docker', 'image', 'inspect', image], text=True)
    return json.loads(output)[0]


def sources(revision, images):
    if not images:
        raise ValueError('Missing required production images')
    labels = inspect(images[0]).get('Config', {}).get('Labels') or {}
    arguments = json.loads(labels.get('io.moonhub.build.arguments.json', 'null'))
    if not isinstance(arguments, dict) or set(arguments) != set(build_arguments()):
        raise ValueError('Missing or invalid production build arguments')
    expected = fingerprint(arguments)
    for image in images:
        value = inspect(image)
        labels = value.get('Config', {}).get('Labels') or {}
        if (labels.get('org.opencontainers.image.revision') != revision or
                labels.get('io.moonhub.build.arguments') != expected or
                json.loads(labels.get('io.moonhub.build.arguments.json', 'null')) != arguments):
            raise ValueError('Production image source or build arguments differ: ' + image)
    return arguments


def durable(path, text):
    directory = os.path.dirname(os.path.abspath(path))
    descriptor, temporary = tempfile.mkstemp(prefix='.release-', dir=directory)
    try:
        with os.fdopen(descriptor, 'w') as stream:
            stream.write(text)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
        directory_fd = os.open(directory, os.O_RDONLY)
        try:
            os.fsync(directory_fd)
        finally:
            os.close(directory_fd)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def is_moonhub_image_repo(repo):
    if repo in (
        'moonhub',
        'moonhub-controller',
        'moonhub-recovery',
        'moonhub-runner',
        'moonhub-runner-ubuntu',
    ):
        return True
    return (
        '/moonhub-release/' in repo
        or repo.endswith('/moonhub-runner')
        or repo.endswith('/moonhub/web')
    )


def container_image_ids():
    cids = subprocess.check_output(['docker', 'ps', '-aq'], text=True).split()
    cids = [cid for cid in cids if cid]
    if not cids:
        return set()
    output = subprocess.check_output(
        ['docker', 'inspect', '--format', '{{.Image}}'] + cids, text=True
    )
    return {line.strip() for line in output.splitlines() if line.strip()}


def prune_images(keep=5, dry_run=False):
    if keep < 1:
        raise ValueError('keep must be at least 1')
    protected_ids = container_image_ids()
    raw = subprocess.check_output(
        [
            'docker',
            'images',
            '--no-trunc',
            '--format',
            '{{.Repository}}\t{{.Tag}}\t{{.ID}}\t{{.CreatedAt}}',
        ],
        text=True,
    )
    rows = []
    for line in raw.splitlines():
        parts = line.split('\t', 3)
        if len(parts) == 4:
            rows.append(tuple(parts))
    by_repo = {}
    for repo, tag, image_id, created_at in rows:
        if not is_moonhub_image_repo(repo):
            protected_ids.add(image_id)
            continue
        repo_entries = by_repo.setdefault(repo, {})
        previous = repo_entries.get(image_id, '')
        if created_at > previous:
            repo_entries[image_id] = created_at
    for repo_entries in by_repo.values():
        newest = sorted(
            repo_entries.items(), key=lambda item: item[1], reverse=True
        )[:keep]
        for image_id, _ in newest:
            protected_ids.add(image_id)
    tagged_candidates = []
    digest_candidates = []
    seen_tagged = set()
    seen_digest = set()
    for repo, tag, image_id, _ in rows:
        if not is_moonhub_image_repo(repo) or image_id in protected_ids:
            continue
        if tag != '<none>':
            ref = f'{repo}:{tag}'
            if ref not in seen_tagged:
                seen_tagged.add(ref)
                tagged_candidates.append(ref)
        elif image_id not in seen_digest:
            seen_digest.add(image_id)
            digest_candidates.append(image_id)
    candidates = tagged_candidates + digest_candidates
    removed = []
    skipped = []
    if dry_run:
        removed = candidates
    else:
        for target in candidates:
            result = subprocess.run(
                ['docker', 'rmi', target],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            if result.returncode == 0:
                removed.append(target)
            else:
                skipped.append(target)
        subprocess.run(
            ['docker', 'image', 'prune', '-f'],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        subprocess.run(
            ['docker', 'builder', 'prune', '-f', '--filter', 'until=168h'],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
    return {
        'dry_run': dry_run,
        'keep': keep,
        'removed': removed,
        'skipped': skipped,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        'operation',
        choices=['arguments', 'fingerprint', 'sources', 'durable', 'durable-text', 'prune-images'],
    )
    parser.add_argument('--revision')
    parser.add_argument('--images')
    parser.add_argument('--output')
    parser.add_argument('--keep', type=int, default=5)
    parser.add_argument('--dry-run', action='store_true')
    args = parser.parse_args()
    if args.operation == 'arguments':
        print(json.dumps(build_arguments(), sort_keys=True))
    elif args.operation == 'fingerprint':
        print(fingerprint())
    elif args.operation == 'sources':
        if not isinstance(args.revision, str) or len(args.revision) != 40:
            raise ValueError('Expected a full source SHA')
        print(json.dumps(sources(args.revision, json.loads(args.images)), sort_keys=True))
    elif args.operation == 'durable':
        durable(args.output, json.dumps(json.load(sys.stdin), sort_keys=True) + '\n')
    elif args.operation == 'prune-images':
        print(json.dumps(prune_images(keep=args.keep, dry_run=args.dry_run), sort_keys=True))
    else:
        durable(args.output, sys.stdin.read())


if __name__ == '__main__':
    try:
        main()
    except (ValueError, KeyError, OSError, subprocess.CalledProcessError) as error:
        print('Production image release: ' + str(error), file=sys.stderr)
        sys.exit(1)
