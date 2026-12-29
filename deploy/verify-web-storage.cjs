'use strict';

const { readFileSync } = require('node:fs');
const { createRequire } = require('node:module');
const requireStorage = createRequire('/app/moonhub_server/storage/s3/bridge.mjs');

async function verify() {
  const config = JSON.parse(readFileSync('/run/moonhub/blob-storage.json', 'utf8'));
  const { ListObjectsV2Command, S3Client } = requireStorage('@aws-sdk/client-s3');
  const selected = new Set([config.artifacts, config.caches, config.releases ?? config.artifacts]);
  for (const name of selected) {
    const location = config.backends[name];
    if (location.type !== 's3') continue;
    const client = new S3Client({
      region: location.region,
      endpoint: location.endpoint,
      forcePathStyle: location.force_path_style ?? false,
      maxAttempts: 1,
    });
    try {
      await client.send(new ListObjectsV2Command({
        Bucket: location.bucket,
        Prefix: location.prefix + '/',
        MaxKeys: 1,
      }), { abortSignal: AbortSignal.timeout(5000) });
    } finally {
      client.destroy();
    }
  }
  console.log('Web blob storage access verified');
}

// Terminate a stuck credential process even if it ignores the request signal.
const deadline = setTimeout(() => {
  console.error('Web blob storage verification timed out');
  process.exit(1);
}, 20000);
verify().catch(() => {
  console.error('Web blob storage verification failed');
  process.exitCode = 1;
}).finally(() => clearTimeout(deadline));
