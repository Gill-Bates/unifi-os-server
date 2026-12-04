'use strict';

// Validates a Trivy JSON report and prepares it for publication as a release asset.
// A report that fails here is never published and never counted as zero findings.

const DIGEST_RE = /^sha256:[0-9a-f]{64}$/;

// Matches are reported by label only; the matched text itself must not reach logs.
const SENSITIVE_PATTERNS = [
  ['private key', /-----BEGIN [A-Z ]*PRIVATE KEY-----/],
  ['AWS access key', /\b(?:AKIA|ASIA)[0-9A-Z]{16}\b/],
  ['GitHub token', /\bgh[pousr]_[A-Za-z0-9]{30,}\b|\bgithub_pat_[A-Za-z0-9_]{20,}\b/],
  ['Docker Hub token', /\bdckr_pat_[A-Za-z0-9_-]{20,}/],
  ['credential assignment', /\b(?:password|passwd|secret|token|api[_-]?key)\b["']?\s*[:=]\s*["']?[^\s"',]{8,}/i],
  ['CI host path', /\/home\/runner\b|\/github\/(?:workspace|home)\b|\/__w\/|\/tmp\/uos-build-/]
];

const invalid = (reason) => ({ ok: false, kind: 'invalid', reason });
const unsafe = (reason) => ({ ok: false, kind: 'unsafe', reason });
const isObject = (value) => value !== null && typeof value === 'object' && !Array.isArray(value);

function countSeverity(results, severity) {
  let count = 0;
  for (const result of results) {
    for (const vuln of result.Vulnerabilities || []) {
      if (vuln && vuln.Severity === severity) {
        count += 1;
      }
    }
  }
  return count;
}

function validateStructure(report) {
  if (!isObject(report) || !Number.isInteger(report.SchemaVersion)) {
    return 'not a Trivy report (SchemaVersion missing)';
  }
  const results = report.Results === undefined || report.Results === null ? [] : report.Results;
  if (!Array.isArray(results)) {
    return 'Results is not an array';
  }
  for (const result of results) {
    if (!isObject(result)) {
      return 'Results contains a non-object entry';
    }
    if (result.Vulnerabilities !== undefined && result.Vulnerabilities !== null && !Array.isArray(result.Vulnerabilities)) {
      return 'Vulnerabilities is not an array';
    }
  }
  return null;
}

function validateMapping(report, { arch, imageRef, imageId, imageDigest }) {
  if (!imageId || !DIGEST_RE.test(imageId)) {
    return 'the build did not provide a valid image ID to check the report against';
  }
  if (!imageDigest || !DIGEST_RE.test(imageDigest)) {
    return 'the build did not provide a valid image digest to check the report against';
  }
  const meta = isObject(report.Metadata) ? report.Metadata : {};
  const config = isObject(meta.ImageConfig) ? meta.ImageConfig : {};
  if (report.ArtifactName !== imageRef) {
    return `report is for artifact ${JSON.stringify(report.ArtifactName)}, expected ${imageRef}`;
  }
  if (config.architecture !== arch) {
    return `report architecture ${JSON.stringify(config.architecture)} does not match ${arch}`;
  }
  if (meta.ImageID !== imageId) {
    return 'report image ID does not match the image built by this run';
  }
  // The scan runs before the push, so RepoDigests is usually empty; the ID check carries it then.
  const repoDigests = Array.isArray(meta.RepoDigests) ? meta.RepoDigests : [];
  if (repoDigests.length > 0 && !repoDigests.some((entry) => String(entry).endsWith(`@${imageDigest}`))) {
    return 'report repo digests do not contain the pushed image digest';
  }
  return null;
}

// Keeps only the metadata the mapping check needs; build history and image environment can hold credentials.
function reduceMetadata(meta) {
  const config = isObject(meta.ImageConfig) ? meta.ImageConfig : {};
  const reduced = {
    ImageID: meta.ImageID,
    RepoTags: meta.RepoTags,
    RepoDigests: meta.RepoDigests,
    ImageConfig: { architecture: config.architecture, os: config.os }
  };
  return JSON.parse(JSON.stringify(reduced));
}

/**
 * @param {{raw: string, arch: string, imageRef: string, imageId: string, imageDigest: string}} input
 *   `imageId` and `imageDigest` come from the build job outputs.
 * @returns {{ok: true, content: string, critical: number, high: number}
 *   | {ok: false, kind: 'invalid'|'unsafe', reason: string}}
 */
function prepareTrivyReport({ raw, arch, imageRef, imageId, imageDigest }) {
  if (typeof raw !== 'string' || raw.trim() === '') {
    return invalid('report is missing or empty');
  }
  let report;
  try {
    report = JSON.parse(raw);
  } catch {
    return invalid('report is not valid JSON');
  }

  const structureError = validateStructure(report);
  if (structureError) {
    return invalid(structureError);
  }
  const mappingError = validateMapping(report, { arch, imageRef, imageId, imageDigest });
  if (mappingError) {
    return invalid(mappingError);
  }

  const results = report.Results || [];
  const secretCount = results.reduce((sum, result) => sum + (Array.isArray(result.Secrets) ? result.Secrets.length : 0), 0);
  if (secretCount > 0) {
    return unsafe(`secret scanner reported ${secretCount} match(es); the report is not published`);
  }

  const prepared = { ...report, Metadata: reduceMetadata(report.Metadata) };
  const content = `${JSON.stringify(prepared, null, 2)}\n`;
  for (const [label, pattern] of SENSITIVE_PATTERNS) {
    if (pattern.test(content)) {
      return unsafe(`report contains sensitive content (${label}); the report is not published`);
    }
  }

  return {
    ok: true,
    content,
    critical: countSeverity(results, 'CRITICAL'),
    high: countSeverity(results, 'HIGH')
  };
}

module.exports = { prepareTrivyReport };
