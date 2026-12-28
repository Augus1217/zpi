// Interactive behaviors for Zpi documentation portal

async function copyToClipboard(text, btn) {
  try {
    await navigator.clipboard.writeText(text);
  } catch {
    const ta = document.createElement("textarea");
    ta.value = text;
    ta.setAttribute("readonly", "");
    ta.style.position = "fixed";
    ta.style.opacity = "0";
    document.body.appendChild(ta);
    ta.select();
    document.execCommand("copy");
    document.body.removeChild(ta);
  }
  const prev = btn.textContent;
  btn.textContent = "Copied!";
  setTimeout(() => {
    btn.textContent = prev;
  }, 1500);
}

// 1. Attach copy buttons to every code block
document.querySelectorAll(".doc-article pre").forEach((pre) => {
  if (pre.parentElement?.classList.contains("doc-code-wrap")) return;
  const wrap = document.createElement("div");
  wrap.className = "doc-code-wrap";
  pre.parentNode.insertBefore(wrap, pre);
  wrap.appendChild(pre);

  const btn = document.createElement("button");
  btn.type = "button";
  btn.className = "doc-copy-btn";
  btn.textContent = "Copy";
  btn.setAttribute("aria-label", "Copy code snippet");
  btn.addEventListener("click", () => {
    const code = pre.querySelector("code");
    copyToClipboard((code ? code.textContent : pre.textContent) || "", btn);
  });
  wrap.appendChild(btn);
});

// 2. Deep-link heading anchors
document.querySelectorAll(".doc-article section[id] > h2, .doc-article h3[id]").forEach((heading) => {
  const id = heading.id || heading.parentElement?.id;
  if (!id || heading.querySelector(".doc-heading-anchor")) return;
  const link = document.createElement("a");
  link.className = "doc-heading-anchor";
  link.href = `#${id}`;
  link.textContent = "#";
  link.setAttribute("aria-label", `Link to ${heading.textContent.trim()}`);
  heading.appendChild(link);
});

// 3. Tabbed code/config blocks
document.querySelectorAll("[data-doc-tabs]").forEach((group) => {
  const buttons = Array.from(group.querySelectorAll(".doc-tab-btn"));
  const panels = Array.from(group.querySelectorAll(".doc-tab-panel"));
  buttons.forEach((btn) => {
    btn.addEventListener("click", () => {
      const target = btn.dataset.tab;
      buttons.forEach((b) => {
        const active = b.dataset.tab === target;
        b.classList.toggle("active", active);
        b.setAttribute("aria-selected", active ? "true" : "false");
      });
      panels.forEach((p) => {
        p.classList.toggle("active", p.dataset.panel === target);
      });
    });
  });
});

// 4. Mobile TOC drawer toggle
const tocToggle = document.getElementById("docTocToggle");
const sidebar = document.getElementById("docSidebar");
if (tocToggle && sidebar) {
  tocToggle.addEventListener("click", () => {
    const isOpen = sidebar.classList.toggle("open");
    tocToggle.setAttribute("aria-expanded", isOpen ? "true" : "false");
    const chevron = tocToggle.querySelector("[data-chevron]");
    if (chevron) chevron.textContent = isOpen ? "▲" : "▼";
  });
  sidebar.querySelectorAll(".doc-nav-link").forEach((a) => {
    a.addEventListener("click", () => {
      if (window.innerWidth <= 960) {
        sidebar.classList.remove("open");
        tocToggle.setAttribute("aria-expanded", "false");
        const chevron = tocToggle.querySelector("[data-chevron]");
        if (chevron) chevron.textContent = "▼";
      }
    });
  });
}

// 5. Sidebar quick filter (/ or Cmd/Ctrl+K)
const searchInput = document.getElementById("docSearch");
const searchEmpty = document.getElementById("docSearchEmpty");
const navGroups = Array.from(document.querySelectorAll(".doc-nav-group"));

function filterNav(raw) {
  const q = raw.trim().toLowerCase();
  let visibleCount = 0;
  navGroups.forEach((group) => {
    const links = Array.from(group.querySelectorAll(".doc-nav-link"));
    let groupMatches = 0;
    links.forEach((link) => {
      const hay = `${link.textContent} ${link.dataset.keywords || ""}`.toLowerCase();
      const match = !q || hay.includes(q);
      link.style.display = match ? "" : "none";
      if (match) {
        groupMatches += 1;
        visibleCount += 1;
      }
    });
    group.style.display = groupMatches > 0 ? "" : "none";
  });
  if (searchEmpty) {
    searchEmpty.style.display = visibleCount === 0 ? "block" : "none";
  }
}

if (searchInput) {
  searchInput.addEventListener("input", () => filterNav(searchInput.value));
  searchInput.addEventListener("keydown", (e) => {
    if (e.key === "Escape") {
      searchInput.value = "";
      filterNav("");
      searchInput.blur();
    } else if (e.key === "Enter") {
      const first = sidebar?.querySelector('.doc-nav-link:not([style*="display: none"])');
      if (first) {
        first.click();
        searchInput.blur();
      }
    }
  });
  window.addEventListener("keydown", (e) => {
    const tag = document.activeElement?.tagName;
    const typing = tag === "INPUT" || tag === "TEXTAREA" || document.activeElement?.isContentEditable;
    if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "k") {
      e.preventDefault();
      if (sidebar && window.innerWidth <= 960) sidebar.classList.add("open");
      searchInput.focus();
      searchInput.select();
    } else if (e.key === "/" && !typing && !e.metaKey && !e.ctrlKey && !e.altKey) {
      e.preventDefault();
      if (sidebar && window.innerWidth <= 960) sidebar.classList.add("open");
      searchInput.focus();
    }
  });
}

// 6. Scroll-spy active sidebar link
const sections = Array.from(document.querySelectorAll(".doc-article section[id]"));
const navLinksById = new Map();
document.querySelectorAll(".doc-nav-link").forEach((link) => {
  const hash = link.getAttribute("href");
  if (hash && hash.startsWith("#")) navLinksById.set(hash.slice(1), link);
});

function setActiveSection(id) {
  navLinksById.forEach((link, key) => {
    const active = key === id;
    link.classList.toggle("active", active);
    if (active && sidebar && window.innerWidth > 960) {
      const rect = link.getBoundingClientRect();
      const sRect = sidebar.getBoundingClientRect();
      if (rect.top < sRect.top + 48 || rect.bottom > sRect.bottom - 24) {
        link.scrollIntoView({ block: "nearest" });
      }
    }
  });
}

if (sections.length > 0) {
  const observer = new IntersectionObserver(
    (entries) => {
      const visible = entries
        .filter((e) => e.isIntersecting)
        .sort((a, b) => a.boundingClientRect.top - b.boundingClientRect.top);
      if (visible.length > 0) {
        setActiveSection(visible[0].target.id);
      }
    },
    { rootMargin: "-88px 0px -65% 0px", threshold: 0.01 }
  );
  sections.forEach((sec) => observer.observe(sec));

  const initialHash = window.location.hash.replace(/^#/, "");
  setActiveSection(navLinksById.has(initialHash) ? initialHash : sections[0].id);
}
