'use strict';

// Draft-first publication. All GitHub access goes through an injected client, so the flow is testable.

const crypto = require('node:crypto');
const { planRelease, findAssetProblems } = require('./release-state.js');

class ReleaseConflictError extends Error {}

const sha256Of = (data) => crypto.createHash('sha256').update(data).digest('hex');
const describe = (problems) => problems.map((p) => `${p.name} (${p.kind})`).join(', ');

// Planning uses the digest the API reports; the final pre-publish check hashes real downloads.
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
  if (matches.length > 1) {
    throw new ReleaseConflictError(`${matches.length} releases (published or draft) exist for ${tagName}; clean up manually.`);
  }
  return matches[0] || null;
}

/**
 * Read-only step: finds the release of the tag and decides what may happen. Call it before any
 * mutation (tag move, draft, upload).
 * @param {object} input `{client, tagName, assets, requiredNames, replaceExisting}`; `assets` are the expected
 *   `{name, data: Buffer}`, `requiredNames` the asset names this release type must contain.
 *   `replaceExisting` opts into verified draft replacement of a published release.
 * @returns {Promise<object>} publication state for `executePublication`
 * @throws {ReleaseConflictError} when a published release does not hold the expected assets
 */
async function planPublication({ client, tagName, assets, requiredNames = [], replaceExisting = false }) {
  const expected = assets.map(({ name, data }) => ({ name, size: data.length, sha256: sha256Of(data) }));
  const releases = await client.listReleases();
  const original = selectRelease(releases, tagName);
  const stagedTagName = `${tagName}-rebuild`;
  const staged = replaceExisting ? selectRelease(releases, stagedTagName) : null;
  if (staged && !staged.draft) {
    throw new ReleaseConflictError(`Replacement release ${stagedTagName} is already published; clean up manually.`);
  }
  if (replaceExisting && !staged && original && !original.draft) {
    // An identical published release is the target state already; replacing it again would only churn.
    const resolvedOriginal = await resolveAssets(client, original.assets || [], expected);
    const originalPlan = planRelease({ release: { draft: false, assets: resolvedOriginal }, expected, required: requiredNames });
    if (originalPlan.action === 'published-complete') {
      return { existing: original, replaced: null, draftTagName: tagName, plan: originalPlan, expected };
    }
  }
  const replacing = replaceExisting && (staged || (original && !original.draft));
  const existing = replacing ? staged : original;
  const replaced = replacing ? original : null;
  const draftTagName = replacing ? stagedTagName : tagName;
  const resolved = existing ? await resolveAssets(client, existing.assets || [], expected) : [];
  const plan = planRelease({
    release: existing && { draft: existing.draft, assets: resolved },
    expected,
    required: requiredNames
  });
  if (plan.action === 'published-mismatch') {
    throw new ReleaseConflictError(
      `Published release ${tagName} does not match the expected assets: ${describe(plan.problems)}. ` +
      'Nothing was changed; resolve this manually.'
    );
  }
  return { existing, replaced, draftTagName, plan, expected };
}

/**
 * Creates or resumes the draft, uploads and verifies the assets, then publishes.
 * @param {object} input `{client, tagName, params, assets, publication, log, beforePublish}`; `params` are the
 *   release fields name, body, target_commitish, make_latest. `beforePublish` runs once the assets are verified,
 *   right before the replaced release is deleted and the new one published.
 * @returns {Promise<{outcome: 'published'|'published-complete', releaseId: number}>}
 */
async function executePublication({ client, tagName, params, assets, publication, log = () => {}, beforePublish = async () => {} }) {
  const { existing, replaced, draftTagName = tagName, plan, expected } = publication;
  if (plan.action === 'published-complete') {
    log(`Release ${tagName} is already published with all expected assets; nothing to do.`);
    return { outcome: 'published-complete', releaseId: existing.id };
  }

  let release = existing;
  if (plan.action === 'create') {
    // make_latest only matters on publish.
    const { make_latest: ignored, ...draftParams } = params;
    release = await client.createDraft({ ...draftParams, tag_name: draftTagName });
    log(`Created draft release ${release.id} for ${draftTagName}`);
  } else {
    log(`Resuming draft release ${release.id} for ${tagName}: ${plan.upload.length} upload(s), ${plan.remove.length} removal(s)`);
    for (const asset of plan.remove) {
      await client.deleteAsset(asset.id);
    }
  }

  const dataByName = new Map(assets.map((asset) => [asset.name, asset.data]));
  for (const name of plan.upload) {
    await client.uploadAsset(release.id, name, dataByName.get(name));
    log(`Uploaded ${name}`);
  }

  const listed = await client.listAssets(release.id);
  const problems = findAssetProblems(expected, await resolveAssets(client, listed, expected));
  if (problems.length > 0) {
    throw new Error(`Draft release ${release.id} failed verification: ${describe(problems)}. The draft was left unpublished.`);
  }
  // The API digest is only advisory: the bytes a download returns decide.
  const wantedByName = new Map(expected.map((asset) => [asset.name, asset.sha256]));
  const corrupt = [];
  for (const asset of listed) {
    if (sha256Of(await client.downloadAsset(asset.id)) !== wantedByName.get(asset.name)) {
      corrupt.push({ name: asset.name, kind: 'download-mismatch' });
    }
  }
  if (corrupt.length > 0) {
    throw new Error(`Draft release ${release.id} failed verification: ${describe(corrupt)}. The draft was left unpublished.`);
  }

  await beforePublish();
  if (replaced) {
    await client.deleteRelease(replaced.id);
    log(`Deleted release ${replaced.id} for ${tagName} after replacement verification`);
  }
  await client.publish(release.id, { ...params, tag_name: tagName });
  log(`Published release ${release.id} for ${tagName}`);
  return { outcome: 'published', releaseId: release.id };
}

/** Plans and executes in one call; replacement requires the explicit replaceExisting opt-in. */
async function publishRelease({ client, tagName, params, assets, requiredNames, replaceExisting = false, log, beforePublish }) {
  const publication = await planPublication({ client, tagName, assets, requiredNames, replaceExisting });
  return executePublication({ client, tagName, params, assets, publication, log, beforePublish });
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
    deleteRelease: (id) => rest.deleteRelease({ owner, repo, release_id: id }),
    listAssets: (id) => github.paginate(rest.listReleaseAssets, { owner, repo, release_id: id, per_page: 100 }),
    downloadAsset: async (id) => Buffer.from((await rest.getReleaseAsset({
      owner, repo, asset_id: id, headers: { accept: 'application/octet-stream' }
    })).data)
  };
}

module.exports = { planPublication, executePublication, publishRelease, createGithubClient, ReleaseConflictError };
