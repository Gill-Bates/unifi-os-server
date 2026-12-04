'use strict';

// Draft-first publication. All GitHub access goes through an injected client, so the flow is testable.

const crypto = require('node:crypto');
const { planRelease, findAssetProblems } = require('./release-state.js');

class ReleaseConflictError extends Error {}

const sha256Of = (data) => crypto.createHash('sha256').update(data).digest('hex');
const describe = (problems) => problems.map((p) => `${p.name} (${p.kind})`).join(', ');

// Uses the digest the API reports; downloads and hashes only when it is missing.
async function resolveAssets(client, assets, expected) {
  const sizes = new Map(expected.map((asset) => [asset.name, asset.size]));
  const resolved = [];
  for (const asset of assets) {
    let sha256 = null;
    const match = /^sha256:([0-9a-f]{64})$/.exec(String(asset.digest || ''));
    if (match) {
      sha256 = match[1];
    } else if (sizes.get(asset.name) === asset.size && asset.state === 'uploaded') {
      sha256 = sha256Of(await client.downloadAsset(asset.id));
    }
    resolved.push({ id: asset.id, name: asset.name, size: asset.size, state: asset.state, sha256 });
  }
  return resolved;
}

function selectRelease(releases, tagName) {
  const matches = releases.filter((release) => release.tag_name === tagName);
  const published = matches.filter((release) => !release.draft);
  const drafts = matches.filter((release) => release.draft);
  if (published.length > 1) {
    throw new ReleaseConflictError(`Several published releases exist for ${tagName}; resolve this manually.`);
  }
  if (published.length === 1) {
    return published[0];
  }
  if (drafts.length > 1) {
    throw new ReleaseConflictError(`Several draft releases exist for ${tagName}; remove the extra drafts manually.`);
  }
  return drafts[0] || null;
}

/**
 * Creates or resumes a draft, uploads and verifies the assets, then publishes.
 * A published release is never modified.
 * @param {object} input
 * @param {object} input.client `{listReleases, createDraft, publish, uploadAsset, deleteAsset, listAssets, downloadAsset}`
 * @param {string} input.tagName
 * @param {object} input.params Release fields: name, body, target_commitish, make_latest.
 * @param {Array<{name: string, data: Buffer}>} input.assets Expected assets.
 * @param {function(string): void} [input.log]
 * @returns {Promise<{outcome: 'published'|'published-complete', releaseId: number}>}
 * @throws {ReleaseConflictError} when a published release does not hold the expected assets
 */
async function publishRelease({ client, tagName, params, assets, log = () => {} }) {
  const expected = assets.map(({ name, data }) => ({ name, size: data.length, sha256: sha256Of(data) }));
  const existing = selectRelease(await client.listReleases(), tagName);
  const resolved = existing ? await resolveAssets(client, existing.assets || [], expected) : [];
  const plan = planRelease({ release: existing && { draft: existing.draft, assets: resolved }, expected });

  if (plan.action === 'published-complete') {
    log(`Release ${tagName} is already published with all expected assets; nothing to do.`);
    return { outcome: 'published-complete', releaseId: existing.id };
  }
  if (plan.action === 'published-mismatch') {
    throw new ReleaseConflictError(
      `Published release ${tagName} does not match the expected assets: ${describe(plan.problems)}. ` +
      'Nothing was changed; resolve this manually.'
    );
  }

  let release = existing;
  if (plan.action === 'create') {
    // make_latest only matters on publish.
    const { make_latest: ignored, ...draftParams } = params;
    release = await client.createDraft({ ...draftParams, tag_name: tagName });
    log(`Created draft release ${release.id} for ${tagName}`);
  } else {
    log(`Resuming draft release ${release.id} for ${tagName}: ${plan.upload.length} upload(s), ${plan.remove.length} replacement(s)`);
    for (const asset of plan.remove) {
      await client.deleteAsset(asset.id);
    }
  }

  const dataByName = new Map(assets.map((asset) => [asset.name, asset.data]));
  for (const name of plan.upload) {
    await client.uploadAsset(release.id, name, dataByName.get(name));
    log(`Uploaded ${name}`);
  }

  const verified = await resolveAssets(client, await client.listAssets(release.id), expected);
  const problems = findAssetProblems(expected, verified);
  if (problems.length > 0) {
    throw new Error(`Draft release ${release.id} failed verification: ${describe(problems)}. The draft was left unpublished.`);
  }

  await client.publish(release.id, { ...params, tag_name: tagName });
  log(`Published release ${release.id} for ${tagName}`);
  return { outcome: 'published', releaseId: release.id };
}

/** Adapts the Octokit instance of actions/github-script to the client interface. */
function createGithubClient(github, { owner, repo }) {
  const rest = github.rest.repos;
  return {
    listReleases: () => github.paginate(rest.listReleases, { owner, repo, per_page: 100 }),
    createDraft: async (params) => (await rest.createRelease({ owner, repo, ...params, draft: true, prerelease: false })).data,
    publish: async (id, params) => (await rest.updateRelease({ owner, repo, release_id: id, ...params, draft: false, prerelease: false })).data,
    uploadAsset: async (id, name, data) => (await rest.uploadReleaseAsset({
      owner, repo, release_id: id, name, data, headers: { 'content-type': 'application/json' }
    })).data,
    deleteAsset: (id) => rest.deleteReleaseAsset({ owner, repo, asset_id: id }),
    listAssets: (id) => github.paginate(rest.listReleaseAssets, { owner, repo, release_id: id, per_page: 100 }),
    downloadAsset: async (id) => Buffer.from((await rest.getReleaseAsset({
      owner, repo, asset_id: id, headers: { accept: 'application/octet-stream' }
    })).data)
  };
}

module.exports = { publishRelease, createGithubClient, ReleaseConflictError };
