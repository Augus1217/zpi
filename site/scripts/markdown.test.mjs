import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { createDocument } from "@mixmark-io/domino";

const read = file => readFileSync(file, "utf8");
const origin = "https://zpiagent.com";
const index = read("public/llms.txt");
const full = read("public/llms-full.txt");

test("llms.txt indexes every Markdown source in the bundle exactly once", () => {
  assert.match(index, /^# Zpi\n\n> /);
  const sources = [...full.matchAll(/^\[Source\]\((.+)\)$/gm)].map(m => m[1]);
  const links = [...index.matchAll(/\]\((https:\/\/zpiagent\.com\/[^)]+\.md)\)/g)].map(m => m[1]);
  assert.deepEqual(links.sort(), sources.sort());
  assert.equal(new Set(links).size, links.length);
  for (const url of links) {
    const md = read("public" + new URL(url).pathname);
    assert.match(md, /^# /);
    assert.ok(full.includes(md), url);
    assert.doesNotMatch(md, /\]\((?!https?:\/\/)/);
  }
  assert.ok(index.includes(origin + "/llms-full.txt"));
});

for (const page of ["docs", "benchmarks", "changelog"]) {
  test(page + " exposes a Markdown alternate with all examples and tables", () => {
    const html = createDocument(read(page + "/index.html"));
    const href = "/" + page + ".md";
    assert.equal(html.querySelector('link[rel="alternate"][type="text/markdown"]').getAttribute("href"), href);
    const md = read("public" + href);
    assert.ok(md.includes(origin + "/" + page + "/"));
    assert.doesNotMatch(md, /<\/?(?:script|nav|div|table|button)\b/);
    for (const example of html.querySelectorAll(".doc-article pre code")) {
      assert.ok(md.includes(example.textContent.trim()), example.textContent);
    }
    for (const tab of html.querySelectorAll('[role="tab"]')) {
      assert.ok(md.includes("### " + tab.textContent));
    }
    const rows = [...html.querySelectorAll(".doc-article tr")];
    const lines = md.split("\n").filter(line => line.startsWith("| ") && !line.startsWith("| ---"));
    assert.equal(lines.length, rows.length);
    for (const [i, row] of rows.entries()) {
      assert.equal(lines[i].split(/(?<!\\)\|/).length, row.children.length + 2, lines[i]);
    }
  });
}

test("application metadata links to the documentation and screenshot", () => {
  const doc = createDocument(read("index.html"));
  const app = JSON.parse(doc.querySelector('script[type="application/ld+json"]').textContent);
  assert.equal(app.softwareHelp.url, origin + "/docs/");
  assert.ok(readFileSync("public" + new URL(app.screenshot).pathname).length > 0);
  assert.ok(doc.querySelector('a[href="/llms.txt"]'));
});
