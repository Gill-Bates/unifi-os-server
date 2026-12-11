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

const SEVERITIES = new Set(['UNKNOWN', 'LOW', 'MEDIUM', 'HIGH', 'CRITICAL']);
const isString = (value) => typeof value === 'string' && value !== '';

function validateVulnerabilities(vulnerabilities) {
  if (vulnerabilities === undefined || vulnerabilities === null) {
    return null;
  }
  if (!Array.isArray(vulnerabilities)) {
    return 'Vulnerabilities is not an array';
  }
  for (const vuln of vulnerabilities) {
    if (!isObject(vuln) || !isString(vuln.VulnerabilityID) || !isString(vuln.PkgName) || !SEVERITIES.has(vuln.Severity)) {
      return 'a vulnerability entry lacks VulnerabilityID, PkgName or a known Severity';
    }
  }
  return null;
}

function validateStructure(report) {
  if (!isObject(report) || !Number.isInteger(report.SchemaVersion)) {
    return 'not a Trivy report (SchemaVersion missing)';
  }
  if (!Array.isArray(report.Results) || report.Results.length === 0) {
    return 'Results is missing or empty, so no scanned packages are proven';
  }
  for (const result of report.Results) {
    if (!isObject(result) || !isString(result.Target) || !isString(result.Class)) {
      return 'Results contains an entry without Target and Class';
    }
    const error = validateVulnerabilities(result.Vulnerabilities);
    if (error) {
      return error;
    }
  }
  // Trivy emits an os-pkgs result for a detected OS even when it has no findings; without one the scan proves nothing.
  if (!report.Results.some((result) => result.Class === 'os-pkgs')) {
    return 'no OS package result: the scan did not cover the image OS packages';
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

const pick = (source, keys) => Object.fromEntries(keys.filter((key) => typeof source[key] === 'string').map((key) => [key, source[key]]));
const stringList = (value) => (Array.isArray(value) ? value.filter((entry) => typeof entry === 'string') : []);

// Publishes an explicit allowlist; build history, image environment and unknown fields can hold credentials or paths.
function reducedReport(report) {
  const meta = isObject(report.Metadata) ? report.Metadata : {};
  const config = isObject(meta.ImageConfig) ? meta.ImageConfig : {};
  return {
    SchemaVersion: report.SchemaVersion,
    ...pick(report, ['ArtifactName', 'ArtifactType']),
    ...(isObject(report.Trivy) ? { Trivy: pick(report.Trivy, ['Version']) } : {}),
    Metadata: {
      ...pick(meta, ['ImageID']),
      RepoTags: stringList(meta.RepoTags),
      RepoDigests: stringList(meta.RepoDigests),
      ImageConfig: pick(config, ['architecture', 'os'])
    },
    Results: report.Results.map((result) => ({
      ...pick(result, ['Target', 'Class', 'Type']),
      ...(Array.isArray(result.Vulnerabilities)
        ? {
          Vulnerabilities: result.Vulnerabilities.map((vuln) => pick(vuln, [
            'VulnerabilityID', 'PkgName', 'InstalledVersion', 'FixedVersion', 'Severity', 'Title', 'PrimaryURL'
          ]))
        }
        : {})
    }))
  };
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

  const results = report.Results;
  const secretCount = results.reduce((sum, result) => sum + (Array.isArray(result.Secrets) ? result.Secrets.length : 0), 0);
  if (secretCount > 0) {
    return unsafe(`secret scanner reported ${secretCount} match(es); the report is not published`);
  }

  const prepared = reducedReport(report);
  const publishedError = validateStructure(prepared) || validateMapping(prepared, { arch, imageRef, imageId, imageDigest });
  if (publishedError) {
    return invalid(`the reduced report is not valid: ${publishedError}`);
  }
  const content = `${JSON.stringify(prepared, null, 2)}\n`;
  for (const [label, pattern] of SENSITIVE_PATTERNS) {
    if (pattern.test(content)) {
      return unsafe(`report contains sensitive content (${label}); the report is not published`);
    }
  }

  return {
    ok: true,
    content,
    critical: countSeverity(prepared.Results, 'CRITICAL'),
    high: countSeverity(prepared.Results, 'HIGH')
  };
}

/**
 * Decides per architecture whether a report becomes a release asset.
 * @param {object} input
 * @param {object} input.summary Per arch `{status, critical, high}` from the build's summary step; not mutated.
 * @param {function(string): ?string} input.readReport Returns the raw report of an arch or null.
 * @param {function(string): object} input.imageFor Returns `{imageRef, imageId, imageDigest}` for an arch.
 * @param {function(string): string} input.urlFor Durable asset URL of an arch.
 * @returns {{trivy: object, assets: Array<{name: string, data: Buffer}>, warnings: string[]}}
 *   `trivy` is the notes input; a rejected report has status 'invalid' (never zero counts).
 */
function selectTrivyReports({ summary, readReport, imageFor, urlFor }) {
  const trivy = {};
  const assets = [];
  const warnings = [];
  for (const arch of Object.keys(summary)) {
    const result = { ...summary[arch] };
    trivy[arch] = result;
    if (result.status !== 'ok') {
      continue;
    }
    const prepared = prepareTrivyReport({ raw: readReport(arch) || '', arch, ...imageFor(arch) });
    let rejection = prepared.ok ? null : { kind: prepared.kind, reason: prepared.reason };
    if (prepared.ok && (String(prepared.critical) !== result.critical || String(prepared.high) !== result.high)) {
      rejection = { kind: 'invalid', reason: 'finding counts differ from the Trivy summary step' };
    }
    if (rejection) {
      warnings.push(`Trivy report (${arch}) is not published as a release asset (${rejection.kind}): ${rejection.reason}`);
      result.status = 'invalid';
      continue;
    }
    assets.push({ name: `trivy-${arch}.json`, data: Buffer.from(prepared.content) });
    result.reportUrl = urlFor(arch);
  }
  return { trivy, assets, warnings };
}

module.exports = { prepareTrivyReport, selectTrivyReports, validateStructure };
