#!/usr/bin/env python3
"""Bound release images in the independent DinD daemon without pruning task data."""
import argparse
import json
import os
import re
import subprocess
import sys

RESERVE_BYTES = 1024 ** 3
RESERVE_INODES = 65536
REVISION_LABEL = 'org.opencontainers.image.revision'
MANAGED_IMAGE = re.compile(
    r'moonhub-runner:([0-9a-f]{12})'
    r'(?:-ci-[1-9][0-9]*-[1-9][0-9]*)?'
    r'(?:-ubuntu-(?:22\.04|24\.04))?'
)


def docker(args, host=None):
    command = ['docker'] + (['-H', host] if host else []) + args
    return subprocess.check_output(command, text=True).strip()


def inspect_images(references, host=None):
    return json.loads(docker(['image', 'inspect', *references], host)) if references else []


def read(path):
    with open(path) as source:
        return json.load(source)


def image_inventory(host):
    identifiers = sorted(set(docker(['image', 'ls', '-aq', '--no-trunc'], host).split()))
    return inspect_images(identifiers, host)


def release_digest(reference, repositories):
    repository, separator, digest = reference.partition('@')
    return bool(separator and repository in repositories and re.fullmatch(r'sha256:[0-9a-f]{64}', digest))


def prune_images(host, images, required, retained, repositories):
    # Resolve live references through Docker so that aliases and image IDs work too.
    protected = {image['Id'] for image in inspect_images(sorted(set(required)), host)}
    containers = docker(['ps', '-aq'], host).split()
    if containers:
        protected.update(container['Image'] for container in json.loads(docker(['inspect', *containers], host)))
    retained = set(retained)
    for image in images:
        tags = image.get('RepoTags') or []
        digests = image.get('RepoDigests') or []
        if image['Id'] in protected or retained.intersection([image['Id'], *tags, *digests]):
            continue
        labels = image.get('Config', {}).get('Labels') or {}
        revision = labels.get(REVISION_LABEL, '')
        if not re.fullmatch(r'[0-9a-f]{40}', revision):
            continue
        # Both configured repositories are dedicated to published runner images.
        # Legacy Debian images predate the environment and build arguments labels.
        obsolete = [digest for digest in digests if release_digest(digest, repositories)]
        for tag in tags:
            match = MANAGED_IMAGE.fullmatch(tag)
            if match and revision.startswith(match[1]):
                obsolete.append(tag)
        for reference in obsolete:
            print('Removing obsolete DinD release image: ' + reference, flush=True)
            # Docker must still reject an image a new container references.
            docker(['image', 'rm', '--no-prune', reference], host)


def data_directory(host):
    """Resolve DockerRootDir through the daemon container's real host mount."""
    info = json.loads(docker(['info', '--format', '{{json .}}'], host))
    root = info['DockerRootDir']
    socket = host.removeprefix('unix://')
    if not host.startswith('unix:///') or not root.startswith('/'):
        raise ValueError('Storage checks require the dedicated local Unix Docker socket')
    candidates = []
    identifiers = docker(['ps', '-q']).split()
    for container in json.loads(docker(['inspect', *identifiers])) if identifiers else []:
        if container['Config']['Hostname'] != info['Name']:
            continue
        mounts = container['Mounts']
        # Confirm this daemon's socket is in the matching container namespace.
        if not any(os.path.realpath(socket).startswith(os.path.realpath(mount['Source']).rstrip('/') + '/')
                   for mount in mounts):
            continue
        for mount in sorted(mounts, key=lambda value: len(value['Destination']), reverse=True):
            destination = mount['Destination'].rstrip('/')
            if root == destination or root.startswith(destination + '/'):
                candidates.append(os.path.join(mount['Source'], os.path.relpath(root, destination)))
                break
    if len(candidates) != 1:
        raise ValueError('Cannot uniquely resolve the DinD data mount; refusing a root-filesystem space guess')
    return os.path.realpath(candidates[0])


def check_space(directory, variants, loaded_digests):
    available = os.statvfs(directory)
    free_bytes = available.f_bavail * available.f_frsize
    free_inodes = available.f_favail
    # Pulls may hold both compressed data and extracted layers.
    size = 0
    for variant in variants:
        if variant['image'] in loaded_digests:
            continue
        # History reports uncompressed bytes on both Docker image stores.
        sizes = docker(['image', 'history', '--no-trunc', '--human=false', '--format', '{{.Size}}',
                        variant['local_image']]).splitlines()
        if not sizes or any(not re.fullmatch(r'[0-9]+', value) for value in sizes):
            raise ValueError('Cannot determine uncompressed image layer sizes')
        image_size = sum(map(int, sizes))
        if image_size <= 0:
            raise ValueError('Candidate image must have positive uncompressed layer sizes')
        size += image_size
    required = 2 * size + RESERVE_BYTES
    print(f'DinD storage {directory}: {free_bytes} bytes and {free_inodes} inodes free; '
          f'uncompressed import size {size} bytes; require {required} bytes and {RESERVE_INODES} inodes.', flush=True)
    if free_bytes < required or free_inodes < RESERVE_INODES:
        raise ValueError('Insufficient DinD import/task headroom; free obsolete images or enlarge its dedicated filesystem before retrying. Web remains unchanged')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('operation', choices=['prepare', 'prune', 'headroom'])
    parser.add_argument('--socket', required=True)
    parser.add_argument('--inventory')
    parser.add_argument('--manifest')
    parser.add_argument('--startup')
    parser.add_argument('--current-release')
    parser.add_argument('--switch-journal')
    parser.add_argument('--repository', action='append', default=[])
    args = parser.parse_args()
    if args.operation == 'headroom':
        check_space(data_directory(args.socket), [], set())
        return
    if not all([args.inventory, args.startup, args.current_release]):
        parser.error('image cleanup requires inventory, startup image and current-release path')
    inventory = read(args.inventory)
    required = [args.startup, *inventory['protected_images']]
    state = os.path.dirname(os.path.abspath(args.current_release))
    if os.path.lexists(os.path.join(state, 'pending-release.json')):
        raise ValueError('Unfinished DinD recovery prevents image cleanup')
    if args.operation == 'prepare':
        if not args.switch_journal or not args.manifest:
            parser.error('prepare requires the candidate manifest and switch journal')
        variants = read(args.manifest)['variants']
        before = read(args.switch_journal)['before']
        required.extend([before['config']['runner_image'], *(row['environment']['image'] for row in before['environments'])])
        current = read(args.current_release)['release']['variants'] if os.path.exists(args.current_release) else []
    else:
        variants = read(args.current_release)['release']['variants']
        current = []
        # Persist the pointer's removal before deleting images recovery would need.
        descriptor = os.open(state, os.O_RDONLY)
        try:
            os.fsync(descriptor)
        finally:
            os.close(descriptor)
        required.extend(variant['image'] for variant in variants)
    retained = [variant[key] for variant in variants + current for key in ['image', 'local_image']]
    directory = data_directory(args.socket)
    images = image_inventory(args.socket)
    prune_images(args.socket, images, required, retained, args.repository)
    if args.operation == 'prepare':
        loaded_digests = {digest for image in images for digest in image.get('RepoDigests') or []}
        check_space(directory, variants, loaded_digests)


if __name__ == '__main__':
    try:
        main()
    except (ValueError, KeyError, OSError, subprocess.CalledProcessError) as error:
        print('DinD image retention: ' + str(error), file=sys.stderr)
        sys.exit(1)
