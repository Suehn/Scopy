import assert from "node:assert/strict";
import test from "node:test";
import { readFileSync } from "node:fs";
import { render } from "../src/render.js";
import { BUNDLED_IMAGE_ASSETS, bundledFaviconAssetForHost } from "../src/scopyLocalImageAssets.js";

const fixture = new URL("../../../ScopyTests/Fixtures/Markdown/markdown_link_icons.md", import.meta.url);
const png = "data:image/png;base64," + readFileSync(new URL("../../../ScopyTests/Fixtures/Markdown/Assets/chatgpt-rich/favicon-hsbc-hk-32.png", import.meta.url)).toString("base64");

test("bank links, citations and news/search sources share exact-host branded artwork offline", () => {
  const { html } = render(readFileSync(fixture, "utf8"));
  assert.match(html, /class="scopy-link scopy-link--external"><img src="rich\/favicon-elebank-150.png"[^>]*><span class="scopy-link__label">大象官方说明/);
  assert.match(html, /class="scopy-link scopy-link--external"><img src="rich\/favicon-hsbc-hk-32.png"[^>]*><span class="scopy-link__label">汇丰 FPS 常见问题/);
  assert.match(html, /favicon-hsbc-hk-32.png"[^>]+scopy-source-citation-origin-icon/);
  assert.match(html, /favicon-hsbc-hk-32.png"[^>]+scopy-rich-origin-icon/);
  assert.match(html, /favicon-elebank-150.png"[^>]+scopy-rich-origin-icon/);
  assert.doesNotMatch(html, /scopy-icon--external-link|<img[^>]+src="https?:/);
  for (const name of ["favicon-elebank-150", "favicon-hsbc-hk-32"]) {
    const file = BUNDLED_IMAGE_ASSETS[name].split("/").at(-1);
    assert.deepEqual(readFileSync(new URL(`../../../Scopy/Resources/MarkdownPreview/rich/${file}`, import.meta.url)), readFileSync(new URL(`../../../ScopyTests/Fixtures/Markdown/Assets/chatgpt-rich/${file}`, import.meta.url)));
  }
});

test("labels and lookalike hosts cannot select bank branding", () => {
  for (const host of ["hsbc.com.hk.evil.example", "fake.hsbc.com.hk", "elebank.com.evil.example", "evil-elebank.com"]) {
    assert.equal(bundledFaviconAssetForHost(host), null);
    const { html } = render(`[大象银行 汇丰](https://${host}/)`);
    assert.match(html, new RegExp(`<img src="scopy-source-icon://${host.replace(/\./g, "\\.")}/https"[^>]*scopy-link-origin-icon`));
    assert.doesNotMatch(html, /favicon-/);
  }
  assert.match(render("[汇丰](https://WWW.HSBC.COM.HK/path)").html, /favicon-hsbc-hk-32/);
  for (const url of ["https://user:pass@www.hsbc.com.hk", "https://www.hsbc.com.hk/%0a", "javascript:alert(1)"]) {
    assert.doesNotMatch(render(`[汇丰](${url})`).html, /scopy-link-origin-icon|favicon-hsbc/);
  }
});

test("descriptive ordinary links reuse only bounded frozen raster favicons and keep their label", () => {
  const url = "https://example.com/details";
  const policy = { linkEnrichment: { [url]: { title: "Different fetched title", favicon: png } } };
  const { html } = render(`正文 [详细步骤](${url})`, policy);
  assert.match(html, /scopy-link-origin-icon/);
  assert.ok(html.includes(png));
  assert.match(html, /<span class="scopy-link__label">详细步骤<\/span>/);
  assert.doesNotMatch(html, /scopy-rich-news|Different fetched title/);
  for (const favicon of ["https://example.com/icon.png", "data:image/svg+xml;base64,PHN2Zz4=", "data:image/png;base64," + "A".repeat(400000)]) {
    assert.match(render(`正文 [步骤](${url})`, { linkEnrichment: { [url]: { favicon } } }).html, /<img src="scopy-source-icon:\/\/example\.com\/https"[^>]*scopy-link-origin-icon/);
  }
});

test("linked images, local files, plugins, tasks and footnotes keep their own icon semantics", () => {
  assert.doesNotMatch(render("[![logo](https://example.com/logo.png)](https://www.hsbc.com.hk)").html, /scopy-link-origin-icon|scopy-icon--external-link/);
  assert.match(render("[![logo](https://example.com/logo.png) 官网](https://www.hsbc.com.hk)").html, /favicon-hsbc-hk/);
  const { html } = render(readFileSync(fixture, "utf8"));
  for (const kind of ["document", "javascript", "code", "image"]) assert.ok(html.includes(`scopy-codex-icon--${kind}`), kind);
  assert.match(html, /scopy-link--plugin" aria-disabled="true"><span class="scopy-mention-icon"><svg/);
  assert.match(html, /type="checkbox" checked disabled/);
  assert.match(html, /data-footnote-ref/);
  assert.doesNotMatch(html, /data-footnote-ref[^>]*><(?:img|svg)/);
});

test("repeated frozen favicons have an aggregate emitted budget", () => {
  const url = "https://example.com/repeat";
  const favicon = "data:image/png;base64," + "A".repeat(262144);
  const { html } = render(Array(25).fill(`[步骤](${url})`).join(" "), { linkEnrichment: { [url]: { favicon } } });
  assert.ok(html.length < 600000);
  assert.equal((html.match(/data:image\/png;base64/g) || []).length, 1);
  assert.equal((html.match(/data-scopy-native-source-icon/g) || []).length, 24);
});

test("native website icons cover arbitrary destinations across prose, references and cards without disclosing paths", () => {
  const source = `正文 [任意站点](https://fresh.example/private/path?token=secret) [同站](https://fresh.example/other)。

([来源][1])

[1]: https://citation.example/story

\`\`\`scopy-rich
{"version":2,"type":"news","items":[{"title":"消息","url":"https://news.example/long/story"}]}
\`\`\`

\`[代码](https://code.example/secret)\`

![图片](scopy-source-icon://image.example/https)`;
  const { html } = render(source);
  for (const host of ["fresh.example", "citation.example", "news.example"]) {
    assert.ok(html.includes(`src="scopy-source-icon://${host}/https"`), host);
  }
  assert.equal((html.match(/src="scopy-source-icon:\/\/fresh.example\/https"/g) || []).length, 2);
  assert.doesNotMatch(html, /src="scopy-source-icon:[^"]*(?:token|secret|story|code.example|image.example)/);
  assert.match(html, /<span class="scopy-link__label">任意站点<\/span>/);
});

test("native icon work is bounded and unsafe URLs never become native requests", () => {
  const source = Array.from({ length: 70 }, (_, i) => `[link](https://site${i}.example/path)`).join(" ");
  const { html } = render(source);
  assert.equal((html.match(/data-scopy-native-source-icon/g) || []).length, 24);
  for (const url of ["https://user:pass@private.example/", "https://site.example/%0a", "https://site.example:8080/path"]) {
    assert.doesNotMatch(render(`[link](${url})`).html, /src="scopy-source-icon:/);
  }
});
