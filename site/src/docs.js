// Interactive behaviors for Zpi documentation portal

const liveRegion = document.getElementById("docLiveRegion");
function announceStatus(message) {
  if (!liveRegion) return;
  liveRegion.textContent = "";
  requestAnimationFrame(() => {
    liveRegion.textContent = message;
  });
}

async function copyToClipboard(text, btn) {
  let ok = false;
  if (navigator.clipboard && typeof navigator.clipboard.writeText === "function") {
    try {
      await navigator.clipboard.writeText(text);
      ok = true;
    } catch {
      ok = false;
    }
  }
  if (!ok) {
    const ta = document.createElement("textarea");
    ta.value = text;
    ta.setAttribute("readonly", "");
    ta.style.position = "fixed";
    ta.style.opacity = "0";
    document.body.appendChild(ta);
    try {
      ta.select();
      ok = Boolean(document.execCommand("copy"));
    } catch {
      ok = false;
    } finally {
      document.body.removeChild(ta);
    }
  }

  const orig = btn.dataset.origLabel || "Copy";
  if (btn._copyTimer) clearTimeout(btn._copyTimer);
  btn.textContent = ok ? "Copied!" : "Copy failed";
  announceStatus(ok ? "Copied code snippet to clipboard." : "Could not copy code snippet.");
  btn._copyTimer = setTimeout(() => {
    btn.textContent = orig;
    btn._copyTimer = null;
  }, 1500);
}

// 1. Attach a dedicated copy header bar above every code block (never overlaps long lines)
document.querySelectorAll(".doc-article pre").forEach((pre) => {
  if (pre.parentElement?.classList.contains("doc-code-wrap")) return;
  const wrap = document.createElement("div");
  wrap.className = "doc-code-wrap";
  const bar = document.createElement("div");
  bar.className = "doc-code-bar";

  const btn = document.createElement("button");
  btn.type = "button";
  btn.className = "doc-copy-btn";
  btn.dataset.origLabel = "Copy";
  btn.textContent = "Copy";
  btn.setAttribute("aria-label", "Copy code snippet");
  btn.addEventListener("click", () => {
    const code = pre.querySelector("code");
    copyToClipboard((code ? code.textContent : pre.textContent) || "", btn);
  });
  bar.appendChild(btn);

  pre.parentNode.insertBefore(wrap, pre);
  wrap.appendChild(bar);
  wrap.appendChild(pre);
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

// 3. Accessible tabbed code/config blocks (ARIA tabs + roving tabindex + arrow keys)
document.querySelectorAll("[data-doc-tabs]").forEach((group) => {
  const buttons = Array.from(group.querySelectorAll(".doc-tab-btn"));
  const panels = Array.from(group.querySelectorAll(".doc-tab-panel"));

  function activateTab(targetBtn, focus) {
    const target = targetBtn.dataset.tab;
    buttons.forEach((b) => {
      const active = b.dataset.tab === target;
      b.classList.toggle("active", active);
      b.setAttribute("aria-selected", active ? "true" : "false");
      b.tabIndex = active ? 0 : -1;
    });
    panels.forEach((p) => {
      const active = p.dataset.panel === target;
      p.classList.toggle("active", active);
      p.hidden = !active;
    });
    if (focus) targetBtn.focus();
  }

  buttons.forEach((btn, idx) => {
    btn.addEventListener("click", () => activateTab(btn, false));
    btn.addEventListener("keydown", (e) => {
      if (e.key === "ArrowRight") {
        e.preventDefault();
        activateTab(buttons[(idx + 1) % buttons.length], true);
      } else if (e.key === "ArrowLeft") {
        e.preventDefault();
        activateTab(buttons[(idx - 1 + buttons.length) % buttons.length], true);
      } else if (e.key === "Home") {
        e.preventDefault();
        activateTab(buttons[0], true);
      } else if (e.key === "End") {
        e.preventDefault();
        activateTab(buttons[buttons.length - 1], true);
      }
    });
  });
});

// 4. Unified mobile TOC drawer state
const tocToggle = document.getElementById("docTocToggle");
const sidebar = document.getElementById("docSidebar");

function setSidebarOpen(open) {
  if (!sidebar) return;
  sidebar.classList.toggle("open", open);
  if (tocToggle) {
    tocToggle.setAttribute("aria-expanded", open ? "true" : "false");
    const chevron = tocToggle.querySelector("[data-chevron]");
    if (chevron) chevron.textContent = open ? "▲" : "▼";
  }
}

if (tocToggle && sidebar) {
  tocToggle.addEventListener("click", () => {
    setSidebarOpen(!sidebar.classList.contains("open"));
  });
  sidebar.querySelectorAll(".doc-nav-link").forEach((a) => {
    a.addEventListener("click", () => {
      if (window.innerWidth <= 960) setSidebarOpen(false);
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
      if (window.innerWidth <= 960) setSidebarOpen(true);
      searchInput.focus();
      searchInput.select();
    } else if (e.key === "/" && !typing && !e.metaKey && !e.ctrlKey && !e.altKey) {
      e.preventDefault();
      if (window.innerWidth <= 960) setSidebarOpen(true);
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
  let scrollRaf = 0;
  function updateActiveFromScroll() {
    scrollRaf = 0;
    const atBottom = window.innerHeight + window.scrollY >= document.documentElement.scrollHeight - 4;
    if (atBottom) {
      setActiveSection(sections[sections.length - 1].id);
      return;
    }
    let current = sections[0].id;
    for (const sec of sections) {
      if (sec.getBoundingClientRect().top <= 120) {
        current = sec.id;
      } else {
        break;
      }
    }
    setActiveSection(current);
  }
  function scheduleScrollUpdate() {
    if (!scrollRaf) scrollRaf = requestAnimationFrame(updateActiveFromScroll);
  }

  window.addEventListener("scroll", scheduleScrollUpdate, { passive: true });
  window.addEventListener("resize", scheduleScrollUpdate, { passive: true });
  window.addEventListener("hashchange", () => {
    const hash = window.location.hash.replace(/^#/, "");
    if (navLinksById.has(hash)) setActiveSection(hash);
  });

  const initialHash = window.location.hash.replace(/^#/, "");
  if (navLinksById.has(initialHash)) {
    setActiveSection(initialHash);
  } else {
    updateActiveFromScroll();
  }
}
