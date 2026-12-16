#!/usr/bin/env python3
"""Build provenance and durable switch journals for explicitly managed DinD images."""
import argparse
import copy
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile

SELECTORS = ('debian-12', 'ubuntu-22.04', 'ubuntu-24.04')
REVISION_LABEL = 'org.opencontainers.image.revision'
ARGS_LABEL = 'io.moonhub.build.arguments'
ARGS_JSON_LABEL = 'io.moonhub.build.arguments.json'


def docker(*args, host=None):
    return subprocess.check_output(['docker'] + (['-H', host] if host else []) + list(args), text=True).strip()


def read(path):
    with open(path) as source:
        return json.load(source)


def durable(path, value):
    directory = os.path.dirname(os.path.abspath(path))
    descriptor, temporary = tempfile.mkstemp(prefix='.release-', dir=directory)
    try:
        with os.fdopen(descriptor, 'w') as stream:
            json.dump(value, stream, sort_keys=True)
            stream.write('\n')
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
        descriptor = os.open(directory, os.O_RDONLY)
        try:
            os.fsync(descriptor)
        finally:
            os.close(descriptor)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def build_arguments():
    return {'MOONBIT_VERSION': os.environ.get('MOONBIT_VERSION') or '1.0.0-rc2+ca74ebe6d',
            'MOONHUB_USE_CN_MIRRORS': os.environ.get('MOONHUB_USE_CN_MIRRORS') or '0'}


def fingerprint(arguments=None):
    return hashlib.sha256(json.dumps(build_arguments() if arguments is None else arguments, sort_keys=True).encode()).hexdigest()


def variants(preflight):
    ids = preflight['managed']
    return sorted({value['environment']['selector'] for value in preflight['before']['environments'] if value['id'] in ids})


def tag(revision, selector, image_set=None):
    if selector not in SELECTORS:
        raise ValueError('Unsupported managed selector')
    return 'moonhub-runner:' + revision[:12] + ('-ci-' + image_set if image_set else '') + ('-' + selector if selector != 'debian-12' else '')


def inspect(image, host=None):
    return json.loads(docker('image', 'inspect', image, host=host))[0]


def verify_source(image, revision, host=None, selector=None, arguments=None):
    value = inspect(image, host)
    labels = value.get('Config', {}).get('Labels') or {}
    if labels.get(REVISION_LABEL) != revision or labels.get(ARGS_LABEL) != fingerprint(arguments) or value['Architecture'] != 'amd64' or value['Os'] != 'linux':
        raise ValueError('Image source, build arguments or platform differs: ' + image)
    if selector and labels.get('io.moonhub.runner.environment') != selector:
        raise ValueError('Image userspace variant label differs: ' + image)
    if json.loads(labels.get(ARGS_JSON_LABEL, 'null')) != (build_arguments() if arguments is None else arguments):
        raise ValueError('Image build arguments JSON differs: ' + image)
    return value


def sources(revision, images, *, runner_image=None):
    """Use the artifact's actual arguments, never the production host's settings."""
    if not images or (runner_image is not None and runner_image not in images):
        raise ValueError('Missing required release images')
    arguments = json.loads((inspect(images[0]).get('Config', {}).get('Labels') or {}).get(ARGS_JSON_LABEL, 'null'))
    if not isinstance(arguments, dict) or set(arguments) != set(build_arguments()) or any(not isinstance(v, str) or not v for v in arguments.values()):
        raise ValueError('Missing or invalid image build arguments JSON')
    for image in images:
        verify_source(image, revision, arguments=arguments)
    if runner_image is not None:
        labels = inspect(runner_image).get('Config', {}).get('Labels') or {}
        if labels.get('io.moonhub.runner.environment') != 'debian-12':
            raise ValueError('Runner release image is missing its Debian userspace label')
    return arguments


def from_images(revision, image_set, preflight, images):
    required = sorted(set(variants(preflight)) | {'debian-12'})
    if not re.fullmatch('[1-9][0-9]*-[1-9][0-9]*', image_set or ''):
        raise ValueError('Invalid CI image set')
    if not set(required) <= set(images) or not set(images) <= set(SELECTORS):
        raise ValueError('Missing or unexpected CI release variants')
    arguments = sources(revision, [images[s]['image'] for s in required])
    records = []
    for selector in required:
        reference, local = images[selector]['image'], images[selector]['local_image']
        if not re.fullmatch(r'[^\s@]+@sha256:[a-f0-9]{64}', reference) or local != tag(revision, selector, image_set):
            raise ValueError('Invalid CI digest or batch tag')
        source = verify_source(reference, revision, selector=selector, arguments=arguments)
        if inspect(local)['Id'] != source['Id']:
            raise ValueError('CI local image differs from pinned digest')
        runner, step = checksums(reference)
        records.append({'selector': selector, 'architecture': 'x64', 'platform': 'linux/amd64',
                        'image': reference, 'local_image': local, 'source_sha': revision,
                        'build_arguments': dict(arguments, **({'UBUNTU_VERSION': selector.removeprefix('ubuntu-')} if selector.startswith('ubuntu-') else {})),
                        'runner_sha256': runner, 'step_sha256': step})
    return {'format': 1, 'source_sha': revision, 'image_set': image_set, 'build_arguments': arguments, 'variants': records}


def checksums(image, host=None):
    output = docker('run', '--rm', '--network', 'none', '--read-only', '--cap-drop=ALL',
                    '--security-opt', 'no-new-privileges', '--entrypoint', 'sha256sum', image,
                    '/usr/local/bin/moonhub-runner', '/usr/local/bin/moonhub-runner-step', host=host)
    values = [line.split()[0] for line in output.splitlines()]
    if len(values) != 2 or any(not re.fullmatch('[a-f0-9]{64}', value) for value in values):
        raise ValueError('Invalid runner/step launcher checksum')
    return values


def bake(context, revision, preflight):
    labels = {REVISION_LABEL: revision, ARGS_LABEL: fingerprint(), ARGS_JSON_LABEL: json.dumps(build_arguments(), sort_keys=True)}
    targets = {}
    for selector in variants(preflight):
        if selector == 'debian-12':
            continue  # The production base runner is already a Debian 12 variant.
        targets[selector] = {'context': context, 'dockerfile': 'deploy/ubuntu/Dockerfile', 'target': 'runner',
                             'args': dict(build_arguments(), UBUNTU_VERSION=selector.removeprefix('ubuntu-')),
                             'platforms': ['linux/amd64'], 'tags': [tag(revision, selector)],
                             'output': ['type=docker'], 'labels': labels}
    return targets


def manifest(revision, repository, preflight):
    records = []
    for selector in sorted(set(variants(preflight)) | {'debian-12'}):
        image = tag(revision, selector)
        verify_source(image, revision, selector=selector)
        remote = repository + ':' + revision[:12] + '-' + selector
        # The registry's digest comes from a completed push, never a guessed tag.
        docker('tag', image, remote)
        subprocess.run(['docker', 'push', remote], check=True, stdout=sys.stderr)
        published = inspect(remote)
        digests = [value for value in published.get('RepoDigests', []) if value.startswith(repository + '@sha256:')]
        if len(digests) != 1 or not re.fullmatch(re.escape(repository) + r'@sha256:[a-f0-9]{64}', digests[0]):
            raise ValueError('Published image has no unique registry digest')
        runner, step = checksums(image)
        records.append({'selector': selector, 'architecture': 'x64', 'platform': 'linux/amd64',
                        'image': digests[0], 'local_image': image, 'source_sha': revision,
                        'build_arguments': dict(build_arguments(), **({'UBUNTU_VERSION': selector.removeprefix('ubuntu-')} if selector.startswith('ubuntu-') else {})), 'runner_sha256': runner, 'step_sha256': step})
    return {'format': 1, 'source_sha': revision, 'build_arguments': build_arguments(), 'variants': records}


def journal(preflight, release):
    before = preflight['before']
    after = copy.deepcopy(before)
    by_selector = {value['selector']: value for value in release['variants']}
    for value in after['environments']:
        if value['id'] in preflight['managed']:
            value['environment']['image'] = by_selector[value['environment']['selector']]['image']
    if not after['environments']:
        # Missing policy retains the legacy default-image upgrade path. An
        # explicit empty policy opts out of managing every execution binding.
        if preflight.get('policy') is None:
            after['config']['runner_image'] = by_selector['debian-12']['image']
    else:
        default = next(value for value in after['environments'] if value['is_default'])
        if default['id'] in preflight['managed']:
            after['config']['runner_image'] = default['environment']['image']
    changed = after['config'] != before['config'] or after['environments'] != before['environments']
    after['revision'] = str(int(before['revision']) + int(changed))
    return {'format': 2, 'managed': preflight['managed'], 'policy': preflight.get('policy'), 'before': before, 'after': after, 'release': release}


def verify_release(release, host):
    if release.get('format') != 1 or not re.fullmatch('[a-f0-9]{40}', release.get('source_sha', '')) or not isinstance(release.get('build_arguments'), dict):
        raise ValueError('Invalid release provenance')
    if 'image_set' in release and not re.fullmatch('[1-9][0-9]*-[1-9][0-9]*', release['image_set']):
        raise ValueError('Invalid release image set')
    values = release.get('variants', [])
    selectors = [value['selector'] for value in values]
    if not values or 'debian-12' not in selectors or len(selectors) != len(set(selectors)):
        raise ValueError('Missing or duplicated release variants')
    for value in release['variants']:
        if value['selector'] not in SELECTORS or value.get('architecture') != 'x64' or value.get('platform') != 'linux/amd64' or not re.fullmatch(r'[^\s@]+@sha256:[a-f0-9]{64}', value.get('image', '')):
            raise ValueError('Invalid managed image platform or digest')
        expected_arguments = dict(release['build_arguments'], **({'UBUNTU_VERSION': value['selector'].removeprefix('ubuntu-')} if value['selector'].startswith('ubuntu-') else {}))
        if value['source_sha'] != release['source_sha'] or value['build_arguments'] != expected_arguments:
            raise ValueError('Inconsistent release provenance')
        source = verify_source(value['image'], release['source_sha'], host, value['selector'], release['build_arguments'])
        # Containerd and the classic image store expose different local IDs for
        # the same registry manifest. The pinned digest is stable across stores.
        if value['image'] not in (source.get('RepoDigests') or []) or checksums(value['image'], host) != [value['runner_sha256'], value['step_sha256']]:
            raise ValueError('DinD image content differs from release manifest')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('operation', choices=['policy', 'fingerprint', 'arguments', 'sources', 'from-images', 'bake', 'cache', 'publish', 'journal', 'verify', 'durable', 'sync-recovery'])
    parser.add_argument('--preflight')
    parser.add_argument('--manifest')
    parser.add_argument('--output')
    parser.add_argument('--revision')
    parser.add_argument('--repository')
    parser.add_argument('--context')
    parser.add_argument('--socket')
    parser.add_argument('--policy')
    parser.add_argument('--images')
    parser.add_argument('--image-set')
    parser.add_argument('--runner-image')
    args = parser.parse_args()
    if args.operation == 'policy':
        if not args.policy:
            print('null')
        else:
            if os.path.islink(args.policy) or os.stat(args.policy).st_mode & 0o077:
                raise ValueError('Managed policy must be a private regular JSON file (mode 0600)')
            print(json.dumps(read(args.policy)))
        return
    if args.operation == 'fingerprint':
        print(fingerprint())
        return
    if args.operation == 'arguments':
        print(json.dumps(build_arguments(), sort_keys=True))
        return
    if args.operation == 'sync-recovery':
        for name in ['journal.json', 'controller.service', 'moonhub-runner', 'candidate.service', 'candidate-runner']:
            with open(os.path.join(args.context, name), 'rb') as stream:
                os.fsync(stream.fileno())
        descriptor = os.open(args.context, os.O_RDONLY)
        try:
            os.fsync(descriptor)
        finally:
            os.close(descriptor)
        return
    if args.operation == 'durable':
        durable(args.output, json.load(sys.stdin))
        return
    preflight = read(args.preflight) if args.preflight else None
    if args.operation in ['bake', 'cache', 'publish', 'sources', 'from-images'] and not re.fullmatch('[0-9a-f]{40}', args.revision or ''):
        raise ValueError('Expected a full source SHA')
    if args.operation == 'sources':
        images = json.loads(args.images)
        print(json.dumps(sources(args.revision, images, runner_image=args.runner_image), sort_keys=True))
    elif args.operation == 'from-images':
        if not re.fullmatch('[1-9][0-9]*-[1-9][0-9]*', args.image_set or ''):
            raise ValueError('Expected a CI image set')
        durable(args.output, from_images(args.revision, args.image_set, preflight, read(args.images)))
    elif args.operation == 'bake':
        print(json.dumps({'target': bake(args.context, args.revision, preflight)}))
    elif args.operation == 'cache':
        for selector in sorted(set(variants(preflight)) | {'debian-12'}):
            verify_source(tag(args.revision, selector), args.revision, selector=selector)
    elif args.operation == 'publish':
        durable(args.output, manifest(args.revision, args.repository, preflight))
    elif args.operation == 'journal':
        durable(args.output, journal(preflight, read(args.manifest)))
    elif args.operation == 'verify':
        verify_release(read(args.manifest), args.socket)


if __name__ == '__main__':
    try:
        main()
    except (ValueError, KeyError, OSError, subprocess.CalledProcessError) as error:
        print('Managed DinD release: ' + str(error), file=sys.stderr)
        sys.exit(1)
