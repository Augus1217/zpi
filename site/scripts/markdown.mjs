import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname } from "node:path";
import { createDocument } from "@mixmark-io/domino";
import Turndown from "turndown";
import { tables } from "turndown-plugin-gfm";

const origin = "https://zpiagent.com";
const repo = "https://github.com/syuchua/zpi/blob/main/";
const read = file => readFileSync(file, "utf8");
const pages = new Map();

const converter = new Turndown({
  headingStyle: "atx",
  codeBlockStyle: "fenced",
  bulletListMarker: "-",
});
converter.use(tables);
// Pipes in command syntax are literal even inside backticks in a GFM table.
converter.addRule("cell", {
  filter: ["td", "th"],
  replacement(content, node) {
    const prefix = node.previousElementSibling ? "" : "|";
    return prefix + " " + content.replaceAll("|", "\\|") + " |";
  },
});

function fromHtml(page) {
  const doc = createDocument(read(page + "/index.html"));
  const article = doc.querySelector(".doc-article");
  const canonical = doc.querySelector('link[rel="canonical"]').getAttribute("href");
  const intro = doc.querySelector(".doc-hero p");
  const title = doc.querySelector("h1").textContent;
  // Retain every option, including panels hidden until selected in the UI.
  for (const panel of article.querySelectorAll('[role="tabpanel"]')) {
    const heading = doc.createElement("h3");
    heading.textContent = doc.getElementById(panel.getAttribute("aria-labelledby")).textContent;
    panel.insertBefore(heading, panel.firstChild);
  }
  for (const tabs of article.querySelectorAll('[role="tablist"]')) tabs.remove();
  for (const link of article.querySelectorAll("a[href]")) {
    link.setAttribute("href", new URL(link.getAttribute("href"), canonical).href);
  }
  return [
    "# " + (title.startsWith("Zpi") ? title : "Zpi — " + title),
    "[View on zpiagent.com](" + canonical + ")",
    converter.turndown(intro),
    converter.turndown(article),
  ].join("\n\n");
}

// Only publish reviewed user guides. Other repository links stay on GitHub.
const guides = ["install", "settings", "security", "context-mode", "zpi-web"]
  .map(name => "docs/" + name + ".md");
function fromGuide(path) {
  return read("../" + path).trimEnd().replace(/\]\(([^)\s]+)\)/g, (match, href) => {
    if (/^[a-z]+:/i.test(href)) return match;
    const target = new URL(href, origin + "/" + path);
    if (guides.includes(target.pathname.slice(1))) return "](" + target.href + ")";
    return "](" + repo + target.pathname.slice(1) + target.hash + ")";
  });
}

pages.set("docs.md", fromHtml("docs"));
for (const guide of guides) pages.set(guide, fromGuide(guide));
for (const name of ["benchmarks", "changelog"]) pages.set(name + ".md", fromHtml(name));

const bundle = ["# Zpi documentation\n\n[Documentation index](" + origin + "/llms.txt)"];
for (const [path, body] of pages) {
  mkdirSync(dirname("public/" + path), { recursive: true });
  writeFileSync("public/" + path, body + "\n");
  bundle.push("[Source](" + origin + "/" + path + ")\n\n" + body);
}
writeFileSync("public/llms-full.txt", bundle.join("\n\n---\n\n") + "\n");
