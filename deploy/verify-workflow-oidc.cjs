'use strict';

const fs = require('node:fs');
const crypto = require('node:crypto');

function publicJwk(key) {
  const kid = crypto.createHash('sha256').update(key.export({ type: 'spki', format: 'der' })).digest('base64url');
  return { ...key.export({ format: 'jwk' }), kid, alg: 'RS256', use: 'sig' };
}

async function verify() {
  const config = JSON.parse(fs.readFileSync('/run/moonhub/workflow-oidc.json', 'utf8'));
  const active = publicJwk(crypto.createPublicKey(config.private_key));
  const previous = (config.previous_keys ?? []).map(key => publicJwk(crypto.createPublicKey({ key, format: 'jwk' })));
  const expected = new Map([active, ...previous].map(key => [key.kid, key]));
  const request = async path => {
    const response = await fetch('http://127.0.0.1:8080' + path, { signal: AbortSignal.timeout(10000) });
    if (!response.ok) throw Error('OIDC endpoint unavailable');
    return response.json();
  };
  const discovery = await request('/.well-known/openid-configuration');
  const jwks = await request('/-/oidc/jwks');
  if (discovery.issuer !== config.issuer || discovery.jwks_uri !== config.issuer + '/-/oidc/jwks' ||
      !Array.isArray(jwks.keys) || jwks.keys.length !== expected.size) throw Error('OIDC identity mismatch');
  for (const actual of jwks.keys) {
    const key = expected.get(actual.kid);
    if (!key || Object.keys(actual).length !== Object.keys(key).length ||
        !Object.entries(key).every(([field, value]) => actual[field] === value)) throw Error('OIDC signing keys mismatch');
    expected.delete(actual.kid);
  }
  console.log('Workflow OIDC issuer and signing keys verified');
}

verify().catch(() => {
  console.error('Workflow OIDC verification failed');
  process.exitCode = 1;
});
