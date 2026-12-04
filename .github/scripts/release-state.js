'use strict';

// Pure release-state decision: no I/O, so every retry state is unit-testable.

const SHA256_RE = /^[0-9a-f]{64}$/;

// Names become release asset names and local file names, so path tricks and control characters are refused.
const SAFE_NAME_RE = /^[A-Za-z0-9][A-Za-z0-9._-]*$/;

function assertExpected(expected, required = []) {
  if (!Array.isArray(expected) || expected.length === 0) {
    throw new TypeError('expected assets must be a non-empty array');
  }
  const names = new Set();
  for (const asset of expected) {
    if (!asset || typeof asset.name !== 'string' || !SAFE_NAME_RE.test(asset.name) || asset.name.includes('..') || names.has(asset.name)) {
      throw new TypeError('expected assets need unique, safe file names');
    }
    if (!Number.isSafeInteger(asset.size) || asset.size <= 0 || !SHA256_RE.test(String(asset.sha256))) {
      throw new TypeError(`expected asset ${asset.name} needs a non-zero size and a lowercase SHA-256`);
    }
    names.add(asset.name);
  }
  for (const name of required) {
    if (!names.has(name)) {
      throw new TypeError(`required asset ${name} is not among the expected assets`);
    }
  }
}

/**
 * Compares the expected assets with the ones a release holds, in both directions.
 * @param {Array<{name: string, size: number, sha256: string}>} expected
 * @param {Array<{name: string, size: number, sha256: ?string, state?: string}>} actual
 *   `sha256` is null when the digest could not be determined; that never counts as a match.
 * @returns {Array<{name: string, kind: string}>} one problem per expected asset that does not match,
 *   plus `unexpected` for every name that is not expected and `duplicate` for a repeated name
 */
function findAssetProblems(expected, actual) {
  assertExpected(expected);
  const held = actual || [];
  const byName = new Map(held.map((asset) => [asset.name, asset]));
  const counts = new Map();
  for (const asset of held) {
    counts.set(asset.name, (counts.get(asset.name) || 0) + 1);
  }
  const wanted = new Set(expected.map((asset) => asset.name));
  const problems = [];
  for (const want of expected) {
    const have = byName.get(want.name);
    if (!have) {
      problems.push({ name: want.name, kind: 'missing' });
    } else if (counts.get(want.name) > 1) {
      problems.push({ name: want.name, kind: 'duplicate' });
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
  for (const name of [...counts.keys()].filter((key) => !wanted.has(key))) {
    problems.push({ name, kind: 'unexpected' });
  }
  return problems;
}

/**
 * Decides what a (re)run may do with the release of one tag.
 * @param {{release: ?{draft: boolean, assets: Array}, expected: Array, required?: string[]}} input
 *   `release` is null when no release exists for the tag; `required` names assets that must be expected.
 * @returns {{action: 'create'|'resume-draft'|'published-complete'|'published-mismatch',
 *   upload: string[], remove: Array, problems: Array}}
 *   `upload` lists names to upload, `remove` the draft assets to delete first. A published
 *   release is never changed: both lists stay empty and mismatches are only reported.
 */
function planRelease({ release, expected, required = [] }) {
  assertExpected(expected, required);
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

  // A draft is unpublished: wrong, duplicate or foreign assets are deleted, missing ones uploaded.
  const doomed = new Set(problems.filter((problem) => problem.kind !== 'missing').map((problem) => problem.name));
  const upload = problems.filter((problem) => problem.kind !== 'unexpected').map((problem) => problem.name);
  const remove = release.assets.filter((asset) => doomed.has(asset.name));
  return { action: 'resume-draft', upload, remove, problems };
}

module.exports = { planRelease, findAssetProblems };
