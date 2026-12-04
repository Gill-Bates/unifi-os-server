'use strict';

// Pure release-state decision: no I/O, so every retry state is unit-testable.

const SHA256_RE = /^[0-9a-f]{64}$/;

function assertExpected(expected) {
  if (!Array.isArray(expected)) {
    throw new TypeError('expected assets must be an array');
  }
  const names = new Set();
  for (const asset of expected) {
    if (!asset || typeof asset.name !== 'string' || asset.name === '' || names.has(asset.name)) {
      throw new TypeError('expected assets need unique, non-empty names');
    }
    if (!Number.isSafeInteger(asset.size) || asset.size < 0 || !SHA256_RE.test(String(asset.sha256))) {
      throw new TypeError(`expected asset ${asset.name} needs a size and a lowercase SHA-256`);
    }
    names.add(asset.name);
  }
}

/**
 * Compares the expected assets with the ones a release holds.
 * @param {Array<{name: string, size: number, sha256: string}>} expected
 * @param {Array<{name: string, size: number, sha256: ?string, state?: string}>} actual
 *   `sha256` is null when the digest could not be determined; that never counts as a match.
 * @returns {Array<{name: string, kind: string}>} one problem per expected asset that does not match
 */
function findAssetProblems(expected, actual) {
  assertExpected(expected);
  const byName = new Map((actual || []).map((asset) => [asset.name, asset]));
  const problems = [];
  for (const want of expected) {
    const have = byName.get(want.name);
    if (!have) {
      problems.push({ name: want.name, kind: 'missing' });
    } else if (have.state !== undefined && have.state !== 'uploaded') {
      problems.push({ name: want.name, kind: 'incomplete-upload' });
    } else if (have.size !== want.size) {
      problems.push({ name: want.name, kind: 'size-mismatch' });
    } else if (have.sha256 === null || have.sha256 === undefined) {
      problems.push({ name: want.name, kind: 'digest-unverified' });
    } else if (have.sha256 !== want.sha256) {
      problems.push({ name: want.name, kind: 'digest-mismatch' });
    }
  }
  return problems;
}

/**
 * Decides what a (re)run may do with the release of one tag.
 * @param {{release: ?{draft: boolean, assets: Array}, expected: Array}} input
 *   `release` is null when no release exists for the tag.
 * @returns {{action: 'create'|'resume-draft'|'published-complete'|'published-mismatch',
 *   upload: string[], remove: Array, problems: Array}}
 *   `upload` lists names to upload, `remove` the draft assets to delete first. A published
 *   release is never changed: both lists stay empty and mismatches are only reported.
 */
function planRelease({ release, expected }) {
  assertExpected(expected);
  if (!release) {
    return { action: 'create', upload: expected.map((asset) => asset.name), remove: [], problems: [] };
  }

  const problems = findAssetProblems(expected, release.assets);
  if (!release.draft) {
    return {
      action: problems.length === 0 ? 'published-complete' : 'published-mismatch',
      upload: [],
      remove: [],
      problems
    };
  }

  // A draft is unpublished: a wrong or half-uploaded asset is replaced, a missing one uploaded.
  const byName = new Map(release.assets.map((asset) => [asset.name, asset]));
  const upload = problems.map((problem) => problem.name);
  const remove = problems
    .filter((problem) => problem.kind !== 'missing')
    .map((problem) => byName.get(problem.name));
  return { action: 'resume-draft', upload, remove, problems };
}

module.exports = { planRelease, findAssetProblems };
