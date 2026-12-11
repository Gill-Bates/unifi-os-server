'use strict';

// Deletes the objects of a Docker Hub version image that a rebuild replaced.
// Registry API: DELETE /v2/{name}/manifests/{digest} (only untagged, unreferenced manifests; 202 = deleted).

const DIGEST_RE = /^sha256:[0-9a-f]{64}$/;
const ACCEPT = [
  'application/vnd.oci.image.index.v1+json',
  'application/vnd.docker.distribution.manifest.list.v2+json',
  'application/vnd.oci.image.manifest.v1+json',
  'application/vnd.docker.distribution.manifest.v2+json'
].join(', ');

/**
 * @param {object} input `{client, indexDigest, childDigests, log}`; `client` has `listTags()`,
 *   `getManifest(reference)` -> `{status, digest, body}` and `deleteManifest(digest)` -> HTTP status.
 * @returns {Promise<{deleted: string[], kept: string[]}>}
 * @throws {Error} on any status other than deleted or already gone
 */
async function pruneReplacedImage({ client, indexDigest, childDigests = [], log = () => {} }) {
  if (!indexDigest) {
    log('No replaced image to delete.');
    return { deleted: [], kept: [] };
  }
  const candidates = [...new Set([indexDigest, ...childDigests])];
  const invalid = candidates.filter((digest) => !DIGEST_RE.test(digest));
  if (invalid.length > 0) throw new Error(`Invalid digest(s) to delete: ${invalid.join(', ')}`);

  // Every tag counts, including latest and the arch-specific tags: a referenced digest must survive.
  const referenced = new Set();
  for (const tag of await client.listTags()) {
    const manifest = await client.getManifest(tag);
    if (manifest.status === 404) continue;
    if (manifest.status !== 200) throw new Error(`Could not read tag ${tag}: HTTP ${manifest.status}`);
    if (DIGEST_RE.test(manifest.digest || '')) referenced.add(manifest.digest);
    for (const child of (manifest.body && manifest.body.manifests) || []) referenced.add(child.digest);
  }

  const deleted = [];
  const kept = [];
  for (const digest of candidates) {
    if (referenced.has(digest)) {
      log(`Keeping ${digest}: still referenced by a tag`);
      kept.push(digest);
      continue;
    }
    const status = await client.deleteManifest(digest);
    if (status === 404) {
      log(`Already gone: ${digest}`);
    } else if (status === 202) {
      log(`Deleted ${digest}`);
    } else {
      throw new Error(`Deleting ${digest} failed with HTTP ${status}; the step is safe to re-run.`);
    }
    deleted.push(digest);
  }
  return { deleted, kept };
}

function createRegistryClient({ imageName, token, fetchImpl = fetch }) {
  const base = `https://registry-1.docker.io/v2/${imageName}`;
  const request = (url, options = {}) => fetchImpl(url, {
    ...options,
    headers: { Authorization: `Bearer ${token}`, ...(options.headers || {}) },
    signal: AbortSignal.timeout(30_000),
    redirect: 'error'
  });
  return {
    async listTags() {
      const tags = [];
      let last = '';
      for (;;) {
        const response = await request(`${base}/tags/list?n=100${last ? `&last=${encodeURIComponent(last)}` : ''}`);
        if (!response.ok) throw new Error(`Listing tags failed: HTTP ${response.status}`);
        const page = (await response.json()).tags || [];
        if (page.length === 0) return tags;
        tags.push(...page);
        last = page.at(-1);
      }
    },
    async getManifest(reference) {
      const response = await request(`${base}/manifests/${encodeURIComponent(reference)}`, { headers: { Accept: ACCEPT } });
      const digest = response.headers.get('docker-content-digest') || '';
      return { status: response.status, digest, body: response.ok ? await response.json() : null };
    },
    async deleteManifest(digest) {
      return (await request(`${base}/manifests/${digest}`, { method: 'DELETE' })).status;
    }
  };
}

async function fetchRegistryToken({ imageName, username, password, fetchImpl = fetch }) {
  const url = `https://auth.docker.io/token?service=registry.docker.io&scope=repository:${imageName}:pull,delete`;
  const response = await fetchImpl(url, {
    headers: { Authorization: `Basic ${Buffer.from(`${username}:${password}`).toString('base64')}` },
    signal: AbortSignal.timeout(30_000)
  });
  if (!response.ok) throw new Error(`Docker registry token request failed: HTTP ${response.status}`);
  const { token } = await response.json();
  if (!token) throw new Error('Docker registry token response has no token');
  return token;
}

if (require.main === module) {
  (async () => {
    const { IMAGE_NAME, DOCKERHUB_USERNAME, DOCKERHUB_TOKEN, REPLACED_INDEX_DIGEST = '', REPLACED_CHILD_DIGESTS = '' } = process.env;
    if (!REPLACED_INDEX_DIGEST) {
      console.log('No replaced image to delete.');
      return;
    }
    const token = await fetchRegistryToken({ imageName: IMAGE_NAME, username: DOCKERHUB_USERNAME, password: DOCKERHUB_TOKEN });
    const client = createRegistryClient({ imageName: IMAGE_NAME, token });
    await pruneReplacedImage({
      client,
      indexDigest: REPLACED_INDEX_DIGEST,
      childDigests: REPLACED_CHILD_DIGESTS.split(/\s+/).filter(Boolean),
      log: (message) => console.log(message)
    });
  })().catch((error) => {
    console.error(error.message);
    process.exitCode = 1;
  });
}

module.exports = { pruneReplacedImage, createRegistryClient };
