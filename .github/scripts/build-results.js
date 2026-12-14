'use strict';
// Joins the per-architecture records of the build matrix into the outputs the manifest, release,
// and prune jobs read: a matrix job cannot expose one output per leg.
const fs = require('node:fs');
const path = require('node:path');

const ARCHES = ['amd64', 'arm64'];
const FIELDS = ['version', 'digest', 'image_id', 'gate', 'validated_image_id', 'diagnostics_pyz_sha256', 'trivy_status', 'trivy_critical', 'trivy_high'];
const VERSION_RE = /^[0-9]+(\.[0-9]+){2,3}$/;
const SHA_RE = /^sha256:[0-9a-f]{64}$/;
const HEX64_RE = /^[0-9a-f]{64}$/;
const COUNT_RE = /^[0-9]+$/;
const TRIVY_STATUS = new Set(['', 'ok', 'invalid']);

function checkRecord(record, pushed) {
  const { arch } = record;
  for (const field of FIELDS) {
    if (typeof record[field] !== 'string') throw new Error(`${arch}: field ${field} is missing or not a string`);
  }
  if (!VERSION_RE.test(record.version)) throw new Error(`${arch}: invalid version ${JSON.stringify(record.version)}`);
  if (pushed ? !SHA_RE.test(record.digest) : record.digest !== '') {
    throw new Error(`${arch}: ${pushed ? 'pushed image has no valid digest' : 'digest present although nothing was pushed'}`);
  }
  if (record.image_id !== '' && !SHA_RE.test(record.image_id)) throw new Error(`${arch}: invalid image_id`);
  if (record.validated_image_id !== '' && !SHA_RE.test(record.validated_image_id)) throw new Error(`${arch}: invalid validated_image_id`);
  if (!['', 'passed'].includes(record.gate)) throw new Error(`${arch}: invalid gate ${JSON.stringify(record.gate)}`);
  // A pushed image must be exactly the one the passed gate validated.
  if (pushed && (record.gate !== 'passed' || !SHA_RE.test(record.image_id) || record.validated_image_id !== record.image_id)) {
    throw new Error(`${arch}: pushed image is not bound to a passed gate`);
  }
  if (!HEX64_RE.test(record.diagnostics_pyz_sha256)) {
    throw new Error(`${arch}: diagnostics archive hash is missing or not 64 hex characters`);
  }
  if (!TRIVY_STATUS.has(record.trivy_status)) throw new Error(`${arch}: invalid trivy_status`);
  // Findings never block a push, but a missing or unusable scan does.
  if (pushed && record.trivy_status !== 'ok') throw new Error(`${arch}: pushed image has no valid Trivy scan result`);
  for (const field of ['trivy_critical', 'trivy_high']) {
    if (record[field] !== '' && !COUNT_RE.test(record[field])) throw new Error(`${arch}: invalid ${field}`);
  }
}

function collectBuildResults(records, { pushed }) {
  const byArch = new Map();
  for (const record of records) {
    const arch = record && record.arch;
    if (!ARCHES.includes(arch)) throw new Error(`unexpected build record architecture ${JSON.stringify(arch)}`);
    if (byArch.has(arch)) throw new Error(`duplicate build record for ${arch}`);
    byArch.set(arch, record);
  }
  const outputs = {};
  for (const arch of ARCHES) {
    const record = byArch.get(arch);
    if (!record) throw new Error(`missing build record for ${arch}`);
    checkRecord(record, pushed);
    if (outputs.version !== undefined && outputs.version !== record.version) {
      throw new Error(`version mismatch between architectures: ${outputs.version} vs ${arch}=${record.version}`);
    }
    if (outputs.diagnostics_pyz_sha256 !== undefined && outputs.diagnostics_pyz_sha256 !== record.diagnostics_pyz_sha256) {
      throw new Error(`diagnostics archive differs between architectures: ${outputs.diagnostics_pyz_sha256} vs ${arch}=${record.diagnostics_pyz_sha256}`);
    }
    outputs.version = record.version;
    outputs.diagnostics_pyz_sha256 = record.diagnostics_pyz_sha256;
    outputs[`image_digest_${arch}`] = record.digest;
    outputs[`image_id_${arch}`] = record.image_id;
    outputs[`trivy_status_${arch}`] = record.trivy_status;
    outputs[`trivy_critical_${arch}`] = record.trivy_critical;
    outputs[`trivy_high_${arch}`] = record.trivy_high;
  }
  return outputs;
}

function main(dir, env = process.env) {
  if (!['true', 'false'].includes(env.PUSHED)) throw new Error('PUSHED must be true or false');
  if (!env.GITHUB_OUTPUT) throw new Error('GITHUB_OUTPUT is not set');
  const records = fs.readdirSync(dir)
    .filter((name) => /^build-result-[a-z0-9]+\.json$/.test(name))
    .map((name) => JSON.parse(fs.readFileSync(path.join(dir, name), 'utf8')));
  const outputs = collectBuildResults(records, { pushed: env.PUSHED === 'true' });
  // Every value passed a single-line pattern above, so it cannot start a second assignment.
  fs.appendFileSync(env.GITHUB_OUTPUT, Object.entries(outputs).map(([k, v]) => `${k}=${v}\n`).join(''));
  console.log(`Build results: version ${outputs.version}, architectures ${ARCHES.join(', ')}`);
}

if (require.main === module) {
  try {
    main(process.argv[2] || '.');
  } catch (error) {
    console.error(`::error title=Build results invalid::${error.message.replace(/[\r\n]+/g, ' ')}`);
    process.exit(1);
  }
}

module.exports = { collectBuildResults, main };
