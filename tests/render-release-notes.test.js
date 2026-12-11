//
// tests/render-release-notes.test.js
// Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
//

'use strict';
// Run with: node --test tests/*.test.js

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { renderReleaseNotes, htmlToMarkdown } = require('../.github/scripts/render-release-notes.js');

const fixtureDir = path.join(__dirname, 'fixtures');
const readFixture = (name) => fs.readFileSync(path.join(fixtureDir, name), 'utf8');
const baseData = () => JSON.parse(readFixture('release-notes-v5.1.42.json'));
const text = (html) => [{ __typename: 'TextContent', content: html }];

test('v5.1.42 matches the golden file', () => {
  assert.equal(renderReleaseNotes(baseData()), readFixture('release-notes-v5.1.42.md'));
});

test('rendering is deterministic and leaves the input untouched', () => {
  const data = baseData();
  const before = JSON.stringify(data);
  assert.equal(renderReleaseNotes(data), renderReleaseNotes(data));
  assert.equal(JSON.stringify(data), before);
});

test('body has a stable, well-formed structure', () => {
  const body = renderReleaseNotes(baseData());
  const headings = body.split('\n').filter((line) => /^#{1,6} /.test(line));
  assert.deepEqual(headings, [
    '## Release Status', '## Security Scan', '## Upstream Changelog',
    '### Bugfixes', '### Important Notes', '### Rolling Release Notes'
  ]);
  assert.ok(!body.split('\n').some((line) => /^# /.test(line)), 'no top-level heading');
  assert.equal(new Set(headings).size, headings.length);
  assert.doesNotMatch(body, /^(#{2,3}) .*\n\n\1 /m, 'no empty section');
  assert.doesNotMatch(body, /^#{2,3} [^\n]*\n*$/, 'no trailing empty heading');
  assert.equal(body.split('```').length % 2, 1, 'code fences are closed');
  assert.doesNotMatch(body, /<\/?[a-z][^>]*>/i);
  for (const [, dest] of body.matchAll(/\]\(([^)]*)\)/g)) {
    assert.match(dest, /^https:\/\/\S+$/);
  }
  const tableRows = body.split('\n').filter((line) => line.startsWith('|'));
  const columns = (row) => row.split(/(?<!\\)\|/).length;
  assert.equal(tableRows.length, 4);
  assert.deepEqual([...new Set(tableRows.map(columns))], [6]);
});

test('sections follow the fixed order and empty ones are omitted', () => {
  const data = baseData();
  const release = Object.fromEntries(['content', 'newFeatures', 'improvements', 'bugfixes', 'knownIssues', 'importantNotes', 'instructions', 'rollingReleaseNotes']
    .map((key, i) => [key, text(`<p>section ${i}</p>`)]));
  data.notes.release = { ...release, knownIssues: text('<p><br></p>'), improvements: [] };
  const titles = renderReleaseNotes(data).split('\n').filter((line) => line.startsWith('### ')).map((line) => line.slice(4));
  assert.deepEqual(titles, ['Overview', 'New Features', 'Bugfixes', 'Important Notes', 'Instructions', 'Rolling Release Notes']);
});

test('unretrievable official notes get a fallback with the source link in the section', () => {
  const url = 'https://community.ui.com/releases/r/uosserver/5.1.42';
  for (const notes of [undefined, { url, release: null }]) {
    const body = renderReleaseNotes({ ...baseData(), notes });
    const section = body.split('## Upstream Changelog\n\n')[1].split('\n---\n')[0];
    assert.equal(section, `The official release notes could not be retrieved automatically. See the [official UniFi OS Server 5.1.42 release notes](${url}).\n`);
  }
});

test('retrieved but empty official notes get a distinguishable fallback', () => {
  const url = 'https://community.ui.com/releases/r/uosserver/5.1.42';
  const data = baseData();
  data.notes = { url, release: { content: text('<p><br></p>'), bugfixes: [] } };
  const body = renderReleaseNotes(data);
  const section = body.split('## Upstream Changelog\n\n')[1].split('\n---\n')[0];
  assert.equal(section, `The official release notes contain no entries. See the [official UniFi OS Server 5.1.42 release notes](${url}).\n`);
  assert.doesNotMatch(body, /^### /m);
});

test('an unsafe notes URL is replaced by the default source link', () => {
  const data = baseData();
  data.notes.url = 'javascript:alert(1)';
  assert.match(renderReleaseNotes(data), /\]\(https:\/\/community\.ui\.com\/releases\/r\/uosserver\/5\.1\.42\)/);
});

test('zero findings are reported as 0 only for a valid scan', () => {
  const data = baseData();
  data.trivy.amd64 = { status: 'ok', critical: '0', high: '0' };
  assert.match(renderReleaseNotes(data), /\| linux\/amd64 \| ✅ 0 \| ✅ 0 \| \[trivy-findings-amd64\]/);
});

test('an invalid or missing scan is Unknown and never 0', () => {
  const data = baseData();
  data.trivy.amd64 = { status: 'invalid', critical: '0', high: '0' };
  delete data.trivy.arm64;
  const body = renderReleaseNotes(data);
  assert.match(body, /\| linux\/amd64 \| Unknown \| Unknown \| Scan unavailable \|/);
  assert.match(body, /\| linux\/arm64 \| Unknown \| Unknown \| Scan unavailable \|/);
  for (const trivy of [undefined, { amd64: { status: 'ok', critical: 'x', high: '-1' } }]) {
    assert.doesNotMatch(renderReleaseNotes({ ...baseData(), trivy }), /\| (?:✅ )?0 \|/);
  }
});

test('architectures with different results are rendered independently', () => {
  const data = baseData();
  data.trivy.arm64 = { status: 'ok', critical: '1', high: '2' };
  const body = renderReleaseNotes(data);
  assert.match(body, /\| linux\/amd64 \| ❌ 7 \| ⚠️ 20 \|/);
  assert.match(body, /\| linux\/arm64 \| ❌ 1 \| ⚠️ 2 \|/);
});

test('latest is listed only when it was promoted', () => {
  for (const [promoteLatest, expected] of [[true, true], [false, false], ['true', false], [undefined, false]]) {
    const body = renderReleaseNotes({ ...baseData(), promoteLatest });
    assert.equal(body.includes('`latest`'), expected, String(promoteLatest));
    assert.match(body, /- ✅ \*\*Docker Hub:\*\* `5\.1\.42`/);
  }
  assert.doesNotMatch(renderReleaseNotes(baseData()), /docker pull/);
});

test('invalid version, image name or run URL is rejected', () => {
  assert.throws(() => renderReleaseNotes({ ...baseData(), version: '5.1.42`\n```' }), /version/);
  assert.throws(() => renderReleaseNotes({ ...baseData(), version: '' }), /version/);
  assert.throws(() => renderReleaseNotes({ ...baseData(), imageName: 'a b/c' }), /image name/);
  assert.throws(() => renderReleaseNotes({ ...baseData(), runUrl: 'http://example.com/run' }), /run URL/);
  assert.throws(() => renderReleaseNotes({ ...baseData(), runUrl: 'javascript:alert(1)' }), /run URL/);
});

test('HTML converts to Markdown: paragraphs, breaks, lists, emphasis, links, entities', () => {
  assert.equal(htmlToMarkdown('<p>one</p><p>two<br>three</p>'), 'one\n\ntwo\nthree');
  assert.equal(htmlToMarkdown('<ul><li>a</li><li>b<ol><li>x</li><li>y</li></ol></li></ul>'), '- a\n- b\n    1. x\n    2. y');
  assert.equal(htmlToMarkdown('<p><strong>bold</strong> and <em>it</em> <b> </b></p>'), '**bold** and *it*');
  assert.equal(htmlToMarkdown('<p><strong> pad </strong>x</p>'), '**pad** x');
  assert.equal(htmlToMarkdown('<h2>Title</h2><p>text</p>'), '**Title**\n\ntext');
  assert.equal(htmlToMarkdown('<p>a&nbsp;b &lt;i&gt; &#65;&#x42; &amp;amp;</p>'), 'a b \\<i\\> AB \\&amp;');
  assert.equal(htmlToMarkdown('<p><br></p>'), '');
  assert.equal(htmlToMarkdown('<ul><li></li><li>kept</li></ul>'), '- kept');
});

test('a link keeps its text and gets a Markdown-safe destination', () => {
  assert.equal(htmlToMarkdown('<a href="https://x.example/a(b)" target="_blank">Site [1]</a>'), '[Site \\[1\\]](https://x.example/a%28b%29)');
});

test('only http(s) links survive; other schemes degrade to plain text', () => {
  for (const href of ['javascript:alert(1)', 'data:text/html,x', 'vbscript:x', '//evil.example', 'not a url', '']) {
    assert.equal(htmlToMarkdown(`<a href="${href}">click</a>`), 'click', href);
  }
  assert.equal(htmlToMarkdown('<a>no href</a>'), 'no href');
});

test('markup is never passed through and Markdown specials are escaped', () => {
  assert.equal(htmlToMarkdown('<script>alert(1)</script><style>p{}</style>safe'), 'safe');
  assert.equal(htmlToMarkdown('<img src=x onerror=alert(1)>text'), 'text');
  assert.equal(htmlToMarkdown('<p>&lt;script&gt;alert(1)&lt;/script&gt;</p>'), '\\<script\\>alert(1)\\</script\\>');
  assert.equal(htmlToMarkdown('<p>a_b *c* `d` | e [f](g)</p>'), 'a\\_b \\*c\\* \\`d\\` \\| e \\[f\\](g)');
  assert.equal(htmlToMarkdown('<p># not heading</p><p>- not list</p><p>1. not list</p>'), '\\# not heading\n\n\\- not list\n\n\\1. not list');
});

test('a literal exclamation mark never turns a link into an image', () => {
  for (const html of [
    '<p>!<a href="https://a">x</a></p>',
    '<p>wow!<a href="https://a">x</a></p>',
    '<p>!<b><a href="https://a">x</a></b></p>',
    '<p>!<b></b><a href="https://a">x</a></p>',
    '<p><b>!</b><a href="https://a">x</a></p>',
    '<p>!<i><b><a href="https://a">x</a></b></i> and !<a href="https://b">y</a></p>',
    '<ul><li>!<a href="https://a">x</a></li></ul>',
    '<p>&excl;<a href="https://a">x</a> &#33;<a href="https://a">x</a></p>'
  ]) {
    const md = htmlToMarkdown(html);
    assert.doesNotMatch(md, /(?<!\\)!\[/, `${html} -> ${md}`);
    assert.match(md, /\[[a-z]\]\(https:\/\/[ab]\/\)/);
  }
  assert.equal(htmlToMarkdown('<p>!<a href="https://a">x</a></p>'), '\\![x](https://a/)');
});

// Reports raw Markdown or HTML outside code spans; an odd number of backslashes escapes the next character.
// Line-start list markers count as active, so use it only on output without generated list items.
function unescapedMarkdown(markdown) {
  const outside = markdown.replace(/(?<!\\)(`+)(?!`)[\s\S]*?(?<!`)\1(?!`)/g, '');
  const inline = /(?:^|[^\\])(?:\\\\)*(?:!\[|\]\(|<[a-z][^>]*>|<[a-z]+:)|^ {0,3}\[[^\]]*\]:/m;
  const lineStart = /^ {0,3}(?:(?:[-+*>]|\d+[.)]|#{1,6})(?:\s|$)|(?:=+|-+)\s*$)/m;
  return inline.test(outside) || lineStart.test(outside);
}

test('unclosed or nested inline markup never lets raw Markdown through', () => {
  const evil = '![x](https://evil/i.png)';
  for (const html of [
    `<p><code>${evil}</p>`,
    `<p><b><code>${evil}</b></p>`,
    '<p><code><https://evil> [r]: https://e</p>',
    `<p><code>${evil}</p><p>next ${evil}</p>`,
    `<p><b>${evil}`,
    `<p><i>${evil} <b><code>[r]: https://e`,
    `<ul><li><code>${evil}</li></ul>`,
    `<p>\\${evil}</p>`
  ]) {
    // The renderer's own bullet is the only line-start construct allowed here.
    const md = htmlToMarkdown(html);
    assert.equal(unescapedMarkdown(html.includes('<li>') ? md.replace(/^- /, '') : md), false, `${html} -> ${md}`);
  }
  assert.equal(unescapedMarkdown('\\\\![x'), true, 'even backslashes do not escape');
  assert.equal(unescapedMarkdown('\\![x'), false);
  for (const raw of ['1. x', 'a\n2) x', '- x', '+ x', '# h', 'a\n---', 'a\n===', '<a href="u">x', '> q']) {
    assert.equal(unescapedMarkdown(raw), true, raw);
  }
  assert.equal(htmlToMarkdown('<p><code>![x](u)</p>'), '`![x](u)`');
  assert.equal(htmlToMarkdown('<p><a href="https://a">![x](u)</p>'), '[!\\[x\\](u)](https://a/)');
});

test('line-start constructs split across inline elements or line breaks stay escaped', () => {
  for (const html of [
    '<p>1<span></span>. x</p>',
    '<p>a<br>1<span>.</span> x</p>',
    '<p>12<i></i>) x</p>',
    '<p>a<br>#<span></span> x</p>',
    '<p>a<br>-<span></span> x</p>',
    '<p>a<br>+<span></span> x</p>',
    '<p>a<br>=<span></span>=</p>',
    '<p>a<br>-<span></span>-<span></span>-</p>',
    '<p>1<i></i>2<i></i>. x</p>',
    '<p>1<i></i>.<i></i> x</p>',
    '<p><https://e></p>',
    '<p><a@b.c> <https://e> <p x></p>'
  ]) {
    const md = htmlToMarkdown(html);
    assert.equal(unescapedMarkdown(md), false, `${html} -> ${md}`);
  }
  assert.equal(htmlToMarkdown('<p>1<i></i>2<i></i>. x</p>'), '12\\. x');
  assert.equal(htmlToMarkdown('<p>1<i></i>.<i></i> x</p>'), '1\\. x');
  assert.equal(htmlToMarkdown('<ul><li>a<br>1<span>.</span> b</li></ul>'), '- a\n1\\. b');
  assert.equal(htmlToMarkdown('<ol><li>1<span></span>) b</li></ol>'), '1. 1\\) b');
  assert.equal(htmlToMarkdown('<p><https://e></p>'), '\\<https://e\\>');
});

test('mentions and issue references are neutralized with a zero-width space, also across chunks', () => {
  const zw = '\u200b';
  assert.equal(htmlToMarkdown('<p>ping @bob, see #12 and a@b.c</p>'), `ping @${zw}bob, see #${zw}12 and a@b.c`);
  assert.equal(htmlToMarkdown('<p>@<span></span>bob #<span></span>7</p>'), `@${zw}bob #${zw}7`);
  assert.equal(htmlToMarkdown('<p>a<span></span>@b.c</p>'), 'a@b.c');
  assert.equal(htmlToMarkdown('<p>see GH-12 and gh-<i></i>3 xGH-4</p>'), `see GH-${zw}12 and gh-${zw}3 xGH-4`);
  assert.equal(htmlToMarkdown('<p><code>@bob #12</code></p>'), '`@bob #12`');
});

test('scan rows link a durable release asset only for a valid GitHub HTTPS reportUrl', () => {
  const asset = 'https://github.com/o/r/releases/download/v5.1.42/trivy-amd64.json';
  const row = (reportUrl, arch = 'amd64') => {
    const data = baseData();
    data.trivy[arch] = { status: 'ok', critical: '0', high: '0', reportUrl };
    return renderReleaseNotes(data).split('\n').find((line) => line.startsWith(`| linux/${arch} | ✅ 0 `));
  };
  assert.equal(row(asset), `| linux/amd64 | ✅ 0 | ✅ 0 | [trivy-amd64.json](${asset}) |`);
  assert.match(row(undefined), /\[trivy-findings-amd64\]\(.*#artifacts\) \(expires after 90 days\)/);
  for (const bad of ['http://github.com/o/r/a.json', 'https://evil.example/a.json', 'https://github.com.evil.example/a', 42]) {
    assert.match(row(bad), /\[trivy-findings-amd64\].*expires after 90 days/, String(bad));
  }
  const data = baseData();
  data.trivy.amd64 = { status: 'invalid', reportUrl: asset };
  assert.doesNotMatch(renderReleaseNotes(data), /trivy-amd64\.json/);
});

test('scan footnote matches where the reports live', () => {
  const asset = (arch) => `https://github.com/o/r/releases/download/v5.1.42/trivy-${arch}.json`;
  const render = (trivy) => renderReleaseNotes({ ...baseData(), trivy });
  const ok = (arch, reportUrl) => ({ status: 'ok', critical: '0', high: '0', reportUrl });
  const bothAssets = render({ amd64: ok('amd64', asset('amd64')), arm64: ok('arm64', asset('arm64')) });
  assert.match(bothAssets, /attached to this release as assets/);
  assert.doesNotMatch(bothAssets, /90 days/);
  const mixed = render({ amd64: ok('amd64', asset('amd64')), arm64: ok('arm64') });
  assert.match(mixed, /Reports without a release asset are GitHub Actions artifacts/);
  const none = render({ amd64: { status: 'invalid' }, arm64: { status: 'invalid' } });
  assert.doesNotMatch(none, /90 days|attached to this release/);
});

test('unknown, unclosed and mismatched markup degrades to readable text', () => {
  assert.equal(htmlToMarkdown('<custom-x>kept</custom-x> <section>also</section>'), 'kept also');
  assert.equal(htmlToMarkdown('<p>1 < 2 <b>open'), '1 \\< 2 **open**');
  assert.equal(htmlToMarkdown('<p>a</i></b>b</p>'), 'ab');
  assert.equal(htmlToMarkdown(undefined), '');
  assert.equal(htmlToMarkdown(null), '');
});

test('notes with special characters cannot break the surrounding body', () => {
  const data = baseData();
  data.notes.release = { bugfixes: text('<p>Fix | pipe `tick` <b>**x**</b> [a](b)</p>'), content: [{ __typename: 'Other', content: '<p>x</p>' }, null] };
  const body = renderReleaseNotes(data);
  assert.match(body, /### Bugfixes\n\nFix \\\| pipe \\`tick\\` \*\*\\\*\\\*x\\\*\\\*\*\* \\\[a\\\]\(b\)\n\n---\n/);
  assert.doesNotMatch(body, /### Overview/);
});

test('a paragraph inside a list item keeps its bullet and nested paragraphs stay in the item', () => {
  assert.equal(htmlToMarkdown('<ul><li><p>Text</p></li><li>b</li></ul>'), '- Text\n\n- b');
  assert.equal(htmlToMarkdown('<ol><li><p>one</p><p>two</p></li></ol>'), '1. one\n\n   two');
});

test('pre keeps its line breaks in a fence longer than any backtick run; inline code uses backticks', () => {
  assert.equal(htmlToMarkdown('<pre><code>a *b*\n  c &lt;d&gt;\n\n\n-</code></pre>'), '```\na *b*\n  c <d>\n\n\n-\n```');
  assert.equal(htmlToMarkdown('<pre>x ``` y<br>z</pre>'), '````\nx ``` y\nz\n````');
  const hostilePre = '<pre>first\n````\n![image](https://example.test/image.png)\n@name\n`````\nlast</pre>';
  const renderedPre = htmlToMarkdown(hostilePre);
  assert.match(renderedPre, /^``````\n[\s\S]*\n``````$/);
  assert.match(renderedPre, /\n````\n!\[image\]\(https:\/\/example\.test\/image\.png\)\n@name\n`````\n/);
  assert.equal(htmlToMarkdown('<ul><li><pre>a\nb</pre></li></ul>'), '- ```\n  a\n  b\n  ```');
  assert.equal(htmlToMarkdown('<p>run <code>a_b |`c</code> now</p>'), 'run ``a_b |`c`` now');
  assert.equal(htmlToMarkdown('<code>`x`</code>'), '`` `x` ``');
});

test('external tildes and line-start constructs cannot create Markdown structure', () => {
  assert.equal(htmlToMarkdown('<p>~~gone~~</p>'), '\\~\\~gone\\~\\~');
  assert.equal(htmlToMarkdown('<p>a<br>---</p><p>===</p><p>+ x</p><p>2) y</p>'), 'a\n\\---\n\n\\===\n\n\\+ x\n\n\\2) y');
  assert.equal(htmlToMarkdown('<p>a - b 1.5 -x</p>'), 'a - b 1.5 -x');
});

test('a line break inside a link or emphasis keeps the formatting on every line', () => {
  assert.equal(htmlToMarkdown('<a href="https://x.example/">one<br>two</a>'), '[one](https://x.example/)\n[two](https://x.example/)');
  assert.equal(htmlToMarkdown('<p><b>one<br>two</b></p>'), '**one**\n**two**');
});

test('the official source link accepts only HTTPS on Ubiquiti hosts', () => {
  const fallback = /\]\(https:\/\/community\.ui\.com\/releases\/r\/uosserver\/5\.1\.42\)/;
  for (const url of ['https://evil.example/x', 'http://community.ui.com/x', 'https://notui.com/x', 'https://ui.com.evil.example/x', 'https://u:p@ui.com/x']) {
    const data = baseData();
    data.notes.url = url;
    assert.match(renderReleaseNotes(data), fallback, url);
  }
  const data = baseData();
  data.notes.url = 'https://community.ui.com/releases/r/uosserver/5.1.42-x';
  assert.match(renderReleaseNotes(data), /\]\(https:\/\/community\.ui\.com\/releases\/r\/uosserver\/5\.1\.42-x\)/);
});

test('several TextContent blocks become separate paragraphs', () => {
  const data = baseData();
  data.notes.release = { bugfixes: [...text('<p>first</p>'), ...text('<p>second</p>')] };
  assert.match(renderReleaseNotes(data), /### Bugfixes\n\nfirst\n\nsecond\n\n---\n/);
});
