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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('operation', choices=['arguments', 'fingerprint', 'sources', 'durable', 'durable-text'])
    parser.add_argument('--revision')
    parser.add_argument('--images')
    parser.add_argument('--output')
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
    else:
        durable(args.output, sys.stdin.read())


if __name__ == '__main__':
    try:
        main()
    except (ValueError, KeyError, OSError, subprocess.CalledProcessError) as error:
        print('Production image release: ' + str(error), file=sys.stderr)
        sys.exit(1)
