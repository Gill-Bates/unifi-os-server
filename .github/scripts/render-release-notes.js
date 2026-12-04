'use strict';
// Pure renderer for the GitHub Release body: no API calls, no secrets, no I/O.

const IMAGE_REPO_URL = 'https://github.com/Gill-Bates/unifi-os-server';
const DOWNLOADS_URL = 'https://ui.com/download/software/unifi-os-server';
const VERSION_PATTERN = /^[0-9A-Za-z][0-9A-Za-z._-]*$/;
const ARCHES = [['amd64', 'linux/amd64'], ['arm64', 'linux/arm64']];

const NOTE_SECTIONS = [
  ['Overview', 'content'],
  ['New Features', 'newFeatures'],
  ['Improvements', 'improvements'],
  ['Bugfixes', 'bugfixes'],
  ['Known Issues', 'knownIssues'],
  ['Important Notes', 'importantNotes'],
  ['Instructions', 'instructions'],
  ['Rolling Release Notes', 'rollingReleaseNotes']
];

const NAMED_ENTITIES = { nbsp: ' ', lt: '<', gt: '>', amp: '&', quot: '"', apos: "'", '#39': "'" };
const OFFICIAL_HOST = /(?:^|\.)ui\.com$/;
const INLINE_MARKERS = { strong: '**', b: '**', em: '*', i: '*' };
const DROPPED_CONTENT_TAGS = new Set(['script', 'style', 'template', 'iframe', 'object']);
const BLOCK_TAGS = new Set(['p', 'div', 'blockquote', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6']);

function decodeEntities(text) {
  return text.replace(/&(#x[0-9a-f]+|#[0-9]+|[a-z]+);/gi, (match, name) => {
    const key = name.toLowerCase();
    if (Object.prototype.hasOwnProperty.call(NAMED_ENTITIES, key)) {
      return NAMED_ENTITIES[key];
    }
    if (key[0] === '#') {
      const code = key[1] === 'x' ? parseInt(key.slice(2), 16) : parseInt(key.slice(1), 10);
      if (Number.isInteger(code) && code > 0 && code <= 0x10ffff && !(code >= 0xd800 && code <= 0xdfff)) {
        return String.fromCodePoint(code);
      }
    }
    return match;
  });
}

// Escapes untrusted text so it renders as literal text in GFM, also inside table cells.
function escapeMarkdown(text, wordBefore = false) {
  const prefix = wordBefore ? 'a' : '';
  return (prefix + String(text))
    .replace(/[\\`*_[\]<>|~]/g, '\\$&')
    .replace(/&(?=#?[0-9a-z]+;)/gi, '\\&')
    .replace(/(?<![A-Za-z0-9_])@(?=[A-Za-z0-9_])|#(?=[0-9])|(?<![A-Za-z0-9_])GH-(?=[0-9])/gi, '$&\u200b')
    .slice(prefix.length);
}

// Returns a normalized http(s) URL that is safe inside a Markdown link destination, or null.
function safeUrl(value) {
  let url;
  try {
    url = new URL(String(value).trim());
  } catch {
    return null;
  }
  if (url.protocol !== 'https:' && url.protocol !== 'http:') {
    return null;
  }
  return url.href.replace(/[()<>\s]/g, (char) => `%${char.charCodeAt(0).toString(16).toUpperCase().padStart(2, '0')}`);
}

function defaultNotesUrl(version) {
  return `https://community.ui.com/releases/r/uosserver/${version}`;
}

// Accepts only HTTPS URLs on Ubiquiti hosts; used for the link labelled as the official source.
function officialUrl(value) {
  const href = safeUrl(value);
  if (!href) return null;
  const url = new URL(href);
  return url.protocol === 'https:' && !url.username && !url.password && OFFICIAL_HOST.test(url.hostname) ? href : null;
}

// Smallest backtick fence that no backtick run in the content can close.
function backtickFence(content, minimum) {
  const runs = new Set((content.match(/`+/g) || []).map((run) => run.length));
  let length = minimum;
  while (runs.has(length)) length += 1;
  return '`'.repeat(length);
}

function attributeValue(attributes, name) {
  const match = new RegExp(`(?:^|\\s)${name}\\s*=\\s*(?:"([^"]*)"|'([^']*)'|([^\\s"'>]+))`, 'i').exec(attributes);
  return match ? decodeEntities(match[1] ?? match[2] ?? match[3] ?? '') : null;
}

// Converts the small HTML subset Ubiquiti publishes into GFM; unknown markup degrades to plain text.
function htmlToMarkdown(html) {
  const tokenPattern = /<!--[\s\S]*?-->|<(\/?)([a-zA-Z][a-zA-Z0-9-]*)(?=[\s/>])((?:"[^"]*"|'[^']*'|[^>"'])*)>/g;
  const source = String(html ?? '').replace(/\u0000/g, '');
  const frames = [];
  const lists = [];
  const codeBlocks = [];
  let pre = null;
  let out = '';
  let skipUntil = null;
  let last = 0;

  // Every frame ends up closed, so no text path can leave unescaped Markdown behind.
  function closeAllFrames() {
    while (frames.length) closeFrame(frames.pop());
  }

  const endLine = () => {
    closeAllFrames();
    if (out && !out.endsWith('\n')) out += '\n';
  };
  const endBlock = () => { endLine(); if (out && !out.endsWith('\n\n')) out += '\n'; };

  const endsWithMarker = () => /(?:^|\n) *(?:-|\d+\.) $/.test(out);
  const itemIndent = () => {
    const list = lists[lists.length - 1];
    return list && list.inItem ? '    '.repeat(lists.length - 1) + ' '.repeat(list.width) : '';
  };

  // A block directly after a list marker stays on the marker line; later ones are indented into the item.
  function startBlock() {
    if (endsWithMarker()) return;
    endBlock();
    out += itemIndent();
  }

  function addText(raw) {
    if (pre) {
      pre.buf += decodeEntities(raw);
      return;
    }
    const collapsed = decodeEntities(raw).replace(/[\s\u00a0]+/g, ' ');
    const codeFrame = frames.find((frame) => frame.code);
    if (codeFrame) codeFrame.raw += collapsed;
    let text = escapeMarkdown(collapsed, /[A-Za-z0-9_]$/.test(out));
    // Mentions, issue references and ordered-list markers can be split across text chunks.
    if (/(?<![A-Za-z0-9_])@$/.test(out) ? /^\w/.test(text) : /(?:#|(?<![A-Za-z0-9_])GH-)$/i.test(out) && /^[0-9]/.test(text)) text = `\u200b${text}`;
    if (/(?:^|\n) *(?:(?:-|\d+\.) )?\d+$/.test(out)) text = text.replace(/^[.)](?=\s|$)/, '\\$&');
    out += /(?:^|\n) *(?:(?:-|\d+\.) )?$/.test(out)
      ? text.trimStart().replace(/^(#{1,6}(?=\s|$)|[+-](?=\s|$)|\d+[.)](?=\s|$)|[-=]+(?=\s*$))/, '\\$1')
      : text;
  }

  function finishPre() {
    const content = pre.buf.replace(/^\n+/, '').replace(/\s+$/, '');
    const fence = backtickFence(content, 3);
    const indent = itemIndent();
    const lines = [fence, ...content.split('\n'), fence];
    // Held back from the line cleanup below, which would trim and merge code lines.
    codeBlocks.push(lines.map((line, index) => (index ? indent + line : line)).join('\n'));
    out += `\u0000${codeBlocks.length - 1}\u0000`;
    pre = null;
    endBlock();
  }

  function closeFrame(frame) {
    const inner = frame.code ? frame.raw : out.slice(frame.start);
    if (!inner.trim()) {
      return;
    }
    const wrap = (text) => {
      if (frame.code) {
        const fence = backtickFence(text, 1);
        const pad = /^`|`$/.test(text) ? ' ' : '';
        return fence + pad + text + pad + fence;
      }
      return frame.marker ? frame.marker + text + frame.marker : frame.url ? `[${text}](${frame.url})` : text;
    };
    const wrapLine = (line, index) => {
      // List markers of nested items stay outside the formatting; the first line never carries one.
      const [, lead, body, trail] = (index ? /^(\s*(?:(?:-|\d+\.) )?)(.*?)(\s*)$/ : /^(\s*)(.*?)(\s*)$/).exec(line);
      return body ? lead + wrap(body) + trail : line;
    };
    // Formatting is applied per line so a line break inside it keeps the link or emphasis.
    const formatted = frame.code ? wrapLine(inner.replace(/\s*\n\s*/g, ' '), 0) : inner.split('\n').map(wrapLine).join('\n');
    // A literal "!" right before a generated link would turn it into an image.
    const escapeBang = frame.url && formatted.startsWith('[') && out[frame.start - 1] === '!';
    out = out.slice(0, frame.start - (escapeBang ? 1 : 0)) + (escapeBang ? '\\!' : '') + formatted;
    if (escapeBang) {
      frames.forEach((open) => { if (open.start >= frame.start) open.start += 1; });
    }
  }

  function popFrame(tag) {
    const index = frames.map((frame) => frame.tag).lastIndexOf(tag);
    if (index >= 0) frames.splice(index).reverse().forEach(closeFrame);
  }

  function openTag(tag, attributes) {
    if (pre) {
      if (tag === 'br') pre.buf += '\n';
    } else if (tag === 'pre') {
      startBlock();
      pre = { buf: '' };
    } else if (tag === 'code') {
      frames.push({ tag, start: out.length, code: true, raw: '' });
    } else if (tag === 'br') {
      out += '\n';
    } else if (tag === 'ul' || tag === 'ol') {
      endLine();
      lists.push({ ordered: tag === 'ol', count: 0, inItem: false, width: 0 });
    } else if (tag === 'li') {
      endLine();
      const list = lists[lists.length - 1] || { ordered: false, count: 0, inItem: false, width: 0 };
      list.count += 1;
      const marker = list.ordered ? `${list.count}. ` : '- ';
      list.inItem = true;
      list.width = marker.length;
      out += '    '.repeat(Math.max(lists.length - 1, 0)) + marker;
    } else if (BLOCK_TAGS.has(tag)) {
      startBlock();
      if (/^h[1-6]$/.test(tag)) {
        frames.push({ tag, start: out.length, marker: '**' });
      }
    } else if (INLINE_MARKERS[tag]) {
      frames.push({ tag, start: out.length, marker: INLINE_MARKERS[tag] });
    } else if (tag === 'a') {
      frames.push({ tag, start: out.length, url: safeUrl(attributeValue(attributes, 'href') ?? '') });
    }
  }

  function closeTag(tag) {
    if (pre) {
      if (tag === 'pre') finishPre();
    } else if (tag === 'ul' || tag === 'ol') {
      lists.pop();
      endLine();
    } else if (tag === 'li') {
      if (lists.length) lists[lists.length - 1].inItem = false;
      endLine();
    } else if (BLOCK_TAGS.has(tag)) {
      popFrame(tag);
      endBlock();
    } else if (INLINE_MARKERS[tag] || tag === 'a' || tag === 'code') {
      popFrame(tag);
    }
  }

  for (const match of source.matchAll(tokenPattern)) {
    const text = source.slice(last, match.index);
    last = match.index + match[0].length;
    if (skipUntil === null && text) {
      addText(text);
    }
    const [, closing, rawTag = '', attributes = ''] = match;
    const tag = rawTag.toLowerCase();
    if (skipUntil !== null) {
      if (closing && tag === skipUntil) skipUntil = null;
    } else if (!closing && DROPPED_CONTENT_TAGS.has(tag)) {
      skipUntil = tag;
    } else if (tag) {
      if (closing) closeTag(tag); else openTag(tag, attributes);
    }
  }
  if (skipUntil === null) {
    addText(source.slice(last));
  }
  closeAllFrames();
  if (pre) finishPre();

  return out
    .split('\n')
    .map((line) => line.replace(/[ \t]+$/, ''))
    .filter((line, index, lines) => !/^\s*(?:-|\d+\.)\s*$/.test(line) && (line !== '' || lines[index - 1] !== ''))
    .join('\n')
    .trim()
    .replace(/\u0000(\d+)\u0000/g, (match, index) => codeBlocks[Number(index)]);
}

function renderSection(title, blocks) {
  const texts = (Array.isArray(blocks) ? blocks : [])
    .map((entry) => (entry && entry.__typename === 'TextContent' ? htmlToMarkdown(entry.content) : ''))
    .filter(Boolean);
  // Blank lines keep GitHub from merging separate blocks into one paragraph.
  const separated = texts.flatMap((entry, index) => (index ? ['', entry] : [entry]));
  return texts.length ? [`### ${title}`, '', ...separated, ''] : [];
}

function fallbackLine(release, url, version) {
  const link = `[official UniFi OS Server ${version} release notes](${url})`;
  return release
    ? `The official release notes contain no entries. See the ${link}.`
    : `The official release notes could not be retrieved automatically. See the ${link}.`;
}

function renderCount(result, key) {
  const value = result && result.status === 'ok' ? result[key] : null;
  const count = typeof value === 'string' && /^\d+$/.test(value) ? Number(value) : value;
  return Number.isSafeInteger(count) && count >= 0 ? String(count) : 'Unknown';
}

function renderScanRows(trivy, runUrl) {
  let artifactFallback = false;
  let assetLinked = false;
  const rows = ARCHES.map(([arch, platform]) => {
    const result = trivy && trivy[arch];
    const critical = renderCount(result, 'critical');
    const high = renderCount(result, 'high');
    const asset = result && typeof result.reportUrl === 'string' && result.reportUrl.startsWith('https://github.com/')
      ? safeUrl(result.reportUrl)
      : null;
    let report = 'Scan unavailable';
    if (critical !== 'Unknown' && high !== 'Unknown') {
      artifactFallback = artifactFallback || !asset;
      assetLinked = assetLinked || Boolean(asset);
      report = asset
        ? `[trivy-${arch}.json](${asset})`
        : `[trivy-findings-${arch}](${runUrl}#artifacts) (expires after 90 days)`;
    }
    return `| ${platform} | ${critical} | ${high} | ${report} |`;
  });
  return { rows, artifactFallback, assetLinked };
}

/**
 * Builds the complete release body.
 * @param {object} data
 * @param {string} data.version Upstream version, also the image tag.
 * @param {string} data.imageName Docker Hub repository, e.g. `owner/name`.
 * @param {string} data.runUrl https URL of the build run.
 * @param {boolean} data.promoteLatest True only when `latest` was actually promoted.
 * @param {object} [data.trivy] Per architecture `{status: 'ok'|'invalid', critical, high}`.
 * @param {object} [data.notes] `{url, release}`; `release` is the Ubiquiti API record or null.
 */
function renderReleaseNotes(data) {
  const { version, imageName } = data;
  if (typeof version !== 'string' || !VERSION_PATTERN.test(version)) {
    throw new Error('renderReleaseNotes: invalid version');
  }
  if (typeof imageName !== 'string' || !/^[a-z0-9._-]+\/[a-z0-9._-]+$/.test(imageName)) {
    throw new Error('renderReleaseNotes: invalid image name');
  }
  const runUrl = safeUrl(data.runUrl);
  if (!runUrl || !runUrl.startsWith('https://')) {
    throw new Error('renderReleaseNotes: invalid run URL');
  }
  const notes = data.notes || {};
  const notesUrl = officialUrl(notes.url) || defaultNotesUrl(version);
  const sections = NOTE_SECTIONS.flatMap(([title, key]) => renderSection(title, notes.release && notes.release[key]));
  const scan = renderScanRows(data.trivy, runUrl);
  const pull = (tag) => `docker pull ${imageName}:${tag}`;

  return [
    'Community-maintained Docker image of UniFi OS Server, built from the official Ubiquiti installer. ' +
      'Supports linux/amd64 and linux/arm64. UniFi OS Server is a Ubiquiti product; this package is not affiliated with or supported by Ubiquiti.',
    '',
    '## Installation',
    '',
    '```bash',
    pull(version),
    '```',
    '',
    `Use the version tag for reproducible deployments. A Docker Compose setup is described in the [README](${IMAGE_REPO_URL}#readme).`,
    ...(data.promoteLatest === true ? ['', `This release is also published as \`latest\`: \`${pull('latest')}\``] : []),
    '',
    '## Supported Architectures',
    '',
    '| Platform | Status |',
    '|----------|--------|',
    ...ARCHES.map(([, platform]) => `| ${platform} | Available |`),
    '',
    'Architecture-specific tags (`-amd64`, `-arm64`) are removed from Docker Hub after the multi-arch manifest is published. ' +
      'The cleanup can fail, so they may remain.',
    '',
    '## Security Scan Results',
    '',
    '| Architecture | Critical | High | Report |',
    '|--------------|----------|------|--------|',
    ...scan.rows,
    '',
    'Scanned with [Trivy](https://trivy.dev/) for HIGH and CRITICAL vulnerabilities; unfixed CVEs are ignored. ' +
      (scan.artifactFallback
        ? 'Reports without a release asset are GitHub Actions artifacts and are deleted after 90 days; the counts above stay. '
        : scan.assetLinked ? 'The reports are attached to this release as assets. ' : '') +
      '`Unknown` means the scan result was unusable, not that nothing was found.',
    '',
    '## Official UniFi Release Notes',
    '',
    ...(sections.length ? sections : [fallbackLine(notes.release, notesUrl, version), '']),
    '## References',
    '',
    `- [Official UniFi OS Server ${version} release notes](${notesUrl})`,
    `- [Ubiquiti Downloads](${DOWNLOADS_URL})`,
    `- [GitHub Actions build run](${runUrl})`,
    ''
  ].join('\n');
}

module.exports = { renderReleaseNotes, htmlToMarkdown, defaultNotesUrl };

