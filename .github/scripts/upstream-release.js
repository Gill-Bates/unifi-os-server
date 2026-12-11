'use strict';

const DOWNLOAD_API_URL = 'https://download.svc.ui.com/v1/downloads/products/slugs/unifi-os-server';
const VERSION_RE = /^[0-9]+\.[0-9]+\.[0-9]+$/;
const PRODUCT_RE = /^UniFi OS Server .*Linux.*\b(x64|arm64)\b/i;
const INSTALLER_RE = /^https:\/\/(?:ui\.com|dl\.ui\.com|fw-download\.ubnt\.com)\/[A-Za-z0-9._/-]+$/;
const OUTPUT_KEYS = ['version', 'url_x64', 'url_arm64', 'latest_version', 'major', 'source_ref', 'source_sha'];
const SHA_RE = /^[0-9a-f]{40}$/;

function compareVersions(left, right) {
  const a = left.split('.').map(BigInt);
  const b = right.split('.').map(BigInt);
  for (let i = 0; i < a.length; i++) {
    if (a[i] !== b[i]) return a[i] > b[i] ? -1 : 1;
  }
  return left.localeCompare(right);
}

function validateInstallerUrl(value, version, arch) {
  const error = () => new Error(`Invalid official installer URL for ${version} ${arch}`);
  if (typeof value !== 'string' || !INSTALLER_RE.test(value)) throw error();
  const url = new URL(value);
  const versionToken = version.replaceAll('.', '\\.');
  const installerToken = new RegExp(`(?:^|/)unifi-os-server/[^/]*linux-${arch}-${versionToken}(?:-|$)`, 'i');
  // URL parsing resolves dot segments, so they are rejected on the raw value.
  if (!installerToken.test(url.pathname) || value.split('/').some((part) => part === '.' || part === '..')) {
    throw error();
  }
  return value;
}

function selectRelease(payload, requestedVersion = '') {
  if (typeof requestedVersion !== 'string' || (requestedVersion !== '' && !VERSION_RE.test(requestedVersion))) {
    throw new Error('Requested version must have three numeric components, for example 5.1.42');
  }
  if (!payload || !Array.isArray(payload.downloads)) throw new Error('Ubiquiti metadata has no downloads array');
  const releases = new Map();
  for (const item of payload.downloads) {
    if (!item || typeof item.name !== 'string' || typeof item.version !== 'string') continue;
    const product = PRODUCT_RE.exec(item.name);
    if (!product || !VERSION_RE.test(item.version)) continue;
    const arch = product[1].toLowerCase();
    const url = validateInstallerUrl(item.file_url, item.version, arch);
    const release = releases.get(item.version) || {};
    if (release[arch] && release[arch] !== url) {
      throw new Error(`Conflicting installer URLs for ${item.version} ${arch}`);
    }
    release[arch] = url;
    releases.set(item.version, release);
  }
  const latestVersion = [...releases.keys()].sort(compareVersions)[0];
  if (!latestVersion) throw new Error('No stable UniFi OS Server Linux releases found');
  const version = requestedVersion || latestVersion;
  const release = releases.get(version);
  if (!release) throw new Error(`UniFi OS Server ${version} is not available in official downloads`);
  const missing = ['x64', 'arm64'].filter((arch) => !release[arch]);
  if (missing.length) throw new Error(`UniFi OS Server ${version} is missing ${missing.join(', ')} installer`);
  return { version, url_x64: release.x64, url_arm64: release.arm64, latest_version: latestVersion };
}

// Maps a version to the commit that builds it: this commit for the served major, else legacy/v<major>.
function selectSource({ version, servedMajor, headSha, lookupBranch }) {
  if (!/^[0-9]+$/.test(servedMajor)) throw new Error(`Invalid served major: ${servedMajor}`);
  if (!SHA_RE.test(headSha)) throw new Error('The current commit is not a 40-digit SHA');
  const major = version.split('.')[0];
  if (major === servedMajor) return { major, source_ref: headSha, source_sha: headSha };
  if (BigInt(major) > BigInt(servedMajor)) {
    throw new Error(`UniFi OS Server ${version} is newer than major ${servedMajor} served by this branch`);
  }
  const branch = `legacy/v${major}`;
  const sha = lookupBranch(branch);
  if (!SHA_RE.test(sha || '')) {
    throw new Error(`UniFi OS Server ${version} needs the branch ${branch}, which does not exist on origin`);
  }
  return { major, source_ref: branch, source_sha: sha };
}

function lookupBranchOnOrigin(branch) {
  const { spawnSync } = require('node:child_process');
  const result = spawnSync('git', ['ls-remote', '--exit-code', '--heads', 'origin', `refs/heads/${branch}`], { encoding: 'utf8' });
  if (result.status === 2) return '';
  if (result.status !== 0) throw new Error(`Could not query origin for ${branch}: ${result.stderr.trim()}`);
  return result.stdout.split(/\s/)[0];
}

async function resolveRelease({ requestedVersion = '', fetchImpl = fetch } = {}) {
  const response = await fetchImpl(DOWNLOAD_API_URL, { signal: AbortSignal.timeout(30_000), redirect: 'error' });
  if (!response.ok) throw new Error(`Ubiquiti download metadata request failed: HTTP ${response.status}`);
  const release = selectRelease(await response.json(), requestedVersion);
  await Promise.all(['x64', 'arm64'].map(async (arch) => {
    const head = await fetchImpl(release[`url_${arch}`], {
      method: 'HEAD', signal: AbortSignal.timeout(30_000), redirect: 'error'
    });
    if (!head.ok) throw new Error(`UniFi OS Server ${release.version} ${arch} installer is unreachable: HTTP ${head.status}`);
  }));
  return release;
}

if (require.main === module) {
  resolveRelease({ requestedVersion: process.env.INPUT_VERSION || '' }).then((resolved) => {
    const release = { ...resolved, ...selectSource({
      version: resolved.version,
      servedMajor: require('node:fs').readFileSync(process.env.SERVED_MAJOR_FILE || '.github/served-major', 'utf8').trim(),
      headSha: process.env.GITHUB_SHA || '',
      lookupBranch: lookupBranchOnOrigin
    }) };
    const outputs = OUTPUT_KEYS.map((key) => {
      const value = release[key];
      if (typeof value !== 'string' || /[\r\n\x00]/.test(value)) throw new Error(`Invalid single-line output: ${key}`);
      return `${key}=${value}\n`;
    }).join('');
    if (process.env.GITHUB_OUTPUT) require('node:fs').appendFileSync(process.env.GITHUB_OUTPUT, outputs);
    console.log(JSON.stringify(release));
  }).catch((error) => {
    console.error(error.message);
    process.exitCode = 1;
  });
}

module.exports = { DOWNLOAD_API_URL, selectRelease, selectSource, resolveRelease };
