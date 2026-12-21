// Header menu, package search, code block bars, install tabs. The theme
// is theme.js, the search shortcut keys.js and Copy copy.js, from the
// web kit. The markup it builds is ui/*.tsx (Preact).

import { render } from "preact";
import { CodeBlock } from "./ui/code-block.tsx";
import { MAX, Results, SAY, LANG, type Entry } from "./ui/results.tsx";

(() => {
  // Run f and ease el's size to the result (copy.js, the web kit).
  const resize = (el: HTMLElement, f: () => void): void => (window.nabiResize ? window.nabiResize(el, f) : f());

  // Narrow header: the menu button shows the nav below.
  const hdr = document.querySelector<HTMLElement>(".hdr");
  const menu = document.querySelector<HTMLButtonElement>(".hdr .menu");
  if (hdr && menu) {
    const set = (open: boolean): void => {
      hdr.classList.toggle("open", open);
      menu.setAttribute("aria-expanded", open ? "true" : "false");
    };
    menu.addEventListener("click", () => set(!hdr.classList.contains("open")));
    document.addEventListener("keydown", (e) => {
      if (e.key === "Escape" && hdr.classList.contains("open")) { set(false); menu.focus(); }
    });
  }

  // Code blocks in readmes and the guide: a bar with the language and Copy.
  for (const pre of document.querySelectorAll<HTMLPreElement>(".md pre")) {
    const lang = pre.querySelector("code")?.className.match(/language-(\w+)/)?.[1] ?? "";
    const host = document.createDocumentFragment();
    render(<CodeBlock lang={lang} text={(pre.textContent ?? "").replace(/\n$/, "")} />, host);
    const fig = host.firstChild;
    if (!(fig instanceof HTMLElement)) continue;
    pre.replaceWith(fig);
    fig.append(pre);
  }

  // Install boxes: tabs (their Copy buttons are the page's own).
  for (const box of document.querySelectorAll<HTMLElement>(".inst")) {
    const tabs = [...box.querySelectorAll<HTMLElement>(".itabs [role=tab]")];
    const pick = (t: HTMLElement, focus: boolean): void => {
      // The panels differ in height: the box eases to the new one.
      resize(box, () => {
        for (const x of tabs) {
          const on = x === t;
          x.setAttribute("aria-selected", on ? "true" : "false");
          x.tabIndex = on ? 0 : -1;
          document.getElementById(x.getAttribute("aria-controls") ?? "")?.classList.toggle("on", on);
        }
        // The `use` line is the library's: not under `nabi install`.
        box.querySelector(".iuse")?.toggleAttribute("hidden", t.dataset["bin"] === "1");
      });
      if (focus) t.focus();
    };
    tabs.forEach((t, k) => {
      t.addEventListener("click", () => pick(t, false));
      t.addEventListener("keydown", (e) => {
        const d = e.key === "ArrowRight" ? 1 : e.key === "ArrowLeft" ? -1 : 0;
        const next = tabs[(k + d + tabs.length) % tabs.length];
        if (d && next) { e.preventDefault(); pick(next, true); }
      });
    });
  }

  // Package tabs: keep the current one in view, fade an edge with more beyond.
  const bar = document.querySelector<HTMLElement>(".package-head .tabs");
  if (bar) {
    const cur = bar.querySelector("[aria-current]");
    if (cur) {
      // 40px: clear of the fade.
      const a = cur.getBoundingClientRect(), b = bar.getBoundingClientRect();
      if (a.right > b.right - 40) bar.scrollLeft += a.right - b.right + 40;
    }
    const edges = (): void => {
      const max = bar.scrollWidth - bar.clientWidth;
      bar.classList.toggle("more-l", bar.scrollLeft > 1);
      bar.classList.toggle("more-r", bar.scrollLeft < max - 1);
    };
    bar.addEventListener("scroll", edges, { passive: true });
    addEventListener("resize", edges);
    edges();
  }

  // 404.html: name the missing path.
  const lost = document.getElementById("lost-path");
  if (lost) lost.textContent = location.pathname;

  // A package as /api/v1/search lists it (format=json).
  interface Found {
    name: string;
    version: string;
    description: string;
    keywords: string[];
    official: boolean;
    bin?: boolean;
    library?: boolean;
  }
  interface Answer {
    total: number;
    fixed?: string;
    packages: Found[];
  }

  // The words a query looks for (without `official:`), as the server
  // compares them: lowercase, `_` as `-`.
  const fold = (s: string): string => s.toLowerCase().replace(/_/g, "-");
  const termsOf = (query: string): string[] =>
    query.toLowerCase().split(/\s+/).filter((w) => w && !w.startsWith("official:"));

  // A result as a row: where the terms matched (`why`) is worked out here.
  const entryOf = (f: Found, terms: string[]): Entry => {
    const t = fold(f.name), p = fold(f.description), ks = f.keywords.map(fold);
    const ws = terms.map(fold);
    const why: string[] = [];
    if (ws.some((w) => t.includes(w))) why.push("name");
    if (ws.some((w) => p.includes(w))) why.push("description");
    if (ws.some((w) => ks.some((k) => k.includes(w)))) why.push("keywords");
    const e: Entry = { t: f.name, u: "/packages/" + f.name, v: f.library ? SAY[LANG].library : f.version, p: f.description, k: f.keywords, why };
    if (f.official) e.o = 1;
    if (f.bin) e.b = 1;
    return e;
  };

  // The search API (src/server/search.nabi): the first MAX hits, the
  // total, and the corrected query when the typed one matched nothing.
  // A newer query cancels the one in flight.
  let inflight: AbortController | null = null;
  const ask = async (query: string): Promise<Answer | null> => {
    inflight?.abort();
    const ctl = new AbortController();
    inflight = ctl;
    const u = `/api/v1/search?format=json&fix=1&library=1&per_page=${MAX}&q=${encodeURIComponent(query)}`;
    try {
      const r = await fetch(u, { signal: ctl.signal, headers: { Accept: "application/json" } });
      // A query with only a filter, or too long: nothing to show.
      if (r.status === 400) return { total: 0, packages: [] };
      return r.ok ? ((await r.json()) as Answer) : null;
    } catch {
      return null;
    }
  };

  // Header search: a combobox over the search API; Enter without a pick
  // opens the full list filtered (packages/?q=). On a page in another language
  // the rows lead to the pages in it (results.tsx).
  const form = document.querySelector<HTMLFormElement>(".subnav .search");
  const q = form?.querySelector<HTMLInputElement>(".q");
  const box = form?.querySelector<HTMLUListElement>(".results");
  const status = form?.querySelector<HTMLElement>("[role=status]");
  if (form && q && box && status) {
    let sel = -1;
    const opts = (): HTMLAnchorElement[] => [...box.querySelectorAll<HTMLAnchorElement>("[role=option]")];
    const mark = (i: number): void => {
      const as = opts();
      as.forEach((a, k) => a.setAttribute("aria-selected", k === i ? "true" : "false"));
      sel = i;
      const a = as[i];
      if (a) {
        q.setAttribute("aria-activedescendant", a.id);
        a.scrollIntoView({ block: "nearest" });
      } else {
        q.removeAttribute("aria-activedescendant");
      }
    };
    const show = (on: boolean): void => {
      box.hidden = !on;
      q.setAttribute("aria-expanded", on ? "true" : "false");
      if (!on) { q.removeAttribute("aria-activedescendant"); sel = -1; }
    };
    const fill = (hits: Entry[], terms: string[], total: number, fixed: string): void =>
      render(<Results hits={hits} terms={terms} total={total} fixed={fixed} />, box);
    let timer = 0;
    const search = async (): Promise<void> => {
      const query = q.value.trim();
      if (!query) { show(false); status.textContent = ""; return; }
      const a = await ask(query);
      // Stale (the field changed meanwhile) or failed: leave the list.
      if (!a || q.value.trim() !== query) return;
      const fixed = a.fixed ?? "";
      const terms = termsOf(fixed || query);
      const hits = a.packages.map((f) => entryOf(f, terms));
      // An open list eases to its new length; a closed one fades in (.appear).
      if (box.hidden) fill(hits, terms, a.total, fixed);
      else resize(box, () => fill(hits, terms, a.total, fixed));
      show(true);
      status.textContent = SAY[LANG].status(a.total, fixed);
      mark(-1);
    };
    // One request a pause in typing.
    q.addEventListener("input", () => {
      clearTimeout(timer);
      timer = window.setTimeout(() => void search(), 120);
    });
    q.addEventListener("keydown", (ev) => {
      const n = opts().length;
      const picked = opts()[sel];
      if (ev.key === "ArrowDown" && n) { ev.preventDefault(); mark((sel + 1) % n); }
      else if (ev.key === "ArrowUp" && n) { ev.preventDefault(); mark((sel - 1 + n) % n); }
      else if (ev.key === "Enter" && picked) { ev.preventDefault(); location.href = picked.href; }
      else if (ev.key === "Escape") { if (!box.hidden) show(false); else q.blur(); }
    });
    document.addEventListener("click", (ev) => {
      if (!(ev.target instanceof Node) || !form.contains(ev.target)) show(false);
    });

    // The full list is filtered and sorted by the server (?q=, ?sort=);
    // a new order applies as soon as it is picked.
    const sort = document.getElementById("list-sort");
    if (sort instanceof HTMLSelectElement) sort.addEventListener("change", () => sort.form?.submit());
  }
})();
