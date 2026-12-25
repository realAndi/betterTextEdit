/* ═══════════════════════════════════════════════════════════════
   betterTextEdit — product page behaviour

   1 · Scroll progress hairline
   2 · Reveal-on-scroll (IntersectionObserver, staggered)
   3 · Hero screenshot settle
   4 · “Four faces” — one pinned window, four sets of contents
   5 · Statement word-by-word illumination
   6 · Theme grid from the app’s real palettes

   All motion respects prefers-reduced-motion: the CSS kills the
   transitions, and the JS skips the rAF work entirely.
   ═══════════════════════════════════════════════════════════════ */

"use strict";

const REDUCED = matchMedia("(prefers-reduced-motion: reduce)").matches;

/* Four of the twenty-one palettes the app ships with, copied colour for
   colour out of BuiltInThemes.swift. Four rather than all of them because a
   parade of twenty-one is a chore to scroll and the differences stop
   registering after the first handful — these are the well-known ones, and
   they are deliberately not all dark. The Settings screenshot further down
   shows the whole set. */
const THEMES = [
  { id: "tokyo-midnight",  name: "Tokyo Midnight",  dark: true,
    bg: "#1a1b26", fg: "#a9b1d6", kw: "#bb9af7", str: "#9ece6a", fn: "#7aa2f7", num: "#ff9e64" },
  { id: "dracula",         name: "Dracula",         dark: true,
    bg: "#282a36", fg: "#f8f8f2", kw: "#ff79c6", str: "#f1fa8c", fn: "#50fa7b", num: "#bd93f9" },
  { id: "gruvbox-dusk",    name: "Gruvbox Dusk",    dark: true,
    bg: "#282828", fg: "#ebdbb2", kw: "#fb4934", str: "#b8bb26", fn: "#b8bb26", num: "#d3869b" },
  { id: "solarized-light", name: "Solarized Light", dark: false,
    bg: "#fdf6e3", fg: "#657b83", kw: "#859900", str: "#2aa198", fn: "#268bd2", num: "#d33682" },
];

/* ────────────────────────────────────────────────────────────
   1 · Scroll progress hairline
   ──────────────────────────────────────────────────────────── */
const progressBar = document.getElementById("progressBar");
function paintProgress() {
  const max = document.documentElement.scrollHeight - innerHeight;
  progressBar.style.transform =
    `scaleX(${max > 0 ? Math.min(scrollY / max, 1) : 0})`;
}

/* ────────────────────────────────────────────────────────────
   2 · Reveal on scroll
       Elements tagged .reveal slide home once. Siblings inside a
       group stagger, so a grid arrives as a sequence rather than
       as one block.
   ──────────────────────────────────────────────────────────── */
document.querySelectorAll(".bento, .hero-cta, .format-list").forEach(group => {
  [...group.querySelectorAll(".reveal")].forEach((el, i) =>
    el.style.setProperty("--i", i));
});

const revealIO = new IntersectionObserver(entries => {
  for (const e of entries) {
    if (e.isIntersecting) {
      e.target.classList.add("in");
      revealIO.unobserve(e.target);          // fire once, stay revealed
    }
  }
}, { threshold: 0.1, rootMargin: "0px 0px -6% 0px" });

document.querySelectorAll(".reveal").forEach(el => {
  if (!REDUCED) revealIO.observe(el);
  else el.classList.add("in");
});

/* ────────────────────────────────────────────────────────────
   3 · Hero screenshot settle
       A little under full size as it enters, settling to 1 by the
       time it is properly on screen. No tilt: a perspective trick
       makes the screenshot harder to read, which is the opposite
       of what a screenshot is for.
   ──────────────────────────────────────────────────────────── */
const heroShot = document.getElementById("heroShot");
const heroFrame = heroShot?.querySelector(".shot");

function paintHero() {
  if (!heroFrame) return;
  const rect = heroShot.getBoundingClientRect();
  const p = Math.min(Math.max((innerHeight - rect.top) / (innerHeight * 0.9), 0), 1);
  const eased = 1 - Math.pow(1 - p, 3);              // easeOutCubic
  heroFrame.style.setProperty("--grow", (0.965 + 0.035 * eased).toFixed(4));
}

/* ────────────────────────────────────────────────────────────
   4 · “Four faces” — one pinned window, four sets of contents

   The scroller is four viewports tall and its child sticks to the
   top, so scroll position inside it maps straight onto a number
   from 0 to 4: the whole part before the decimal point picks the
   face, and the fraction fills that segment of the rail.

   The pinning is CSS. When the CSS turns it off — narrow screen,
   or reduced motion — matching this state machine to it would be
   a second source of truth, so instead the JS asks the layout: if
   the scroller is not taller than the viewport, the pinning isn’t
   on, and every face should simply be visible.
   ──────────────────────────────────────────────────────────── */
const facesScroller = document.getElementById("facesScroller");
const faces = [...document.querySelectorAll(".face")];
const railItems = [...document.querySelectorAll("#facesRail li")];

function paintFaces() {
  if (!facesScroller || !faces.length) return;

  const rect = facesScroller.getBoundingClientRect();
  const travel = rect.height - innerHeight;
  if (travel <= 0) {                       // pinning is off — show them all
    faces.forEach(f => f.classList.add("is-on"));
    return;
  }

  const progress = Math.min(Math.max(-rect.top / travel, 0), 1) * faces.length;
  const active = Math.min(faces.length - 1, Math.floor(progress));

  faces.forEach((f, i) => f.classList.toggle("is-on", i === active));
  railItems.forEach((li, i) => {
    li.classList.toggle("is-on", i === active);
    li.style.setProperty("--fill",
      Math.min(Math.max(progress - i, 0), 1).toFixed(3));
  });
}

/* One rAF per scroll event for the whole page. Everything scroll-driven hangs
   off this, so a frame never gets two layout reads and two writes.
   The first call is at the very bottom of this file, once every section it
   touches has been set up. */
let ticking = false;
function onScroll() {
  if (ticking || REDUCED) return;
  ticking = true;
  requestAnimationFrame(() => {
    paintHero();
    paintFaces();
    paintThemes();
    paintProgress();
    ticking = false;
  });
}
addEventListener("scroll", onScroll, { passive: true });
addEventListener("resize", onScroll, { passive: true });
if (REDUCED) faces.forEach(f => f.classList.add("is-on"));

/* ────────────────────────────────────────────────────────────
   5 · Statement — words illuminate as the section scrolls by
   ──────────────────────────────────────────────────────────── */
const statement = document.getElementById("statementText");
let words = [];
if (statement) {
  statement.innerHTML = statement.textContent.trim().split(/\s+/)
    .map(w => `<span class="w">${w}</span>`).join(" ");
  words = [...statement.querySelectorAll(".w")];
}

let statementTicking = false;
function lightWords() {
  if (!statement) return;
  const rect = statement.getBoundingClientRect();
  // Start lighting when the block’s top reaches 88% of the viewport and
  // finish by 30%. Linear feels calmest here.
  const p = Math.min(Math.max((innerHeight * 0.88 - rect.top) /
                              (rect.height + innerHeight * 0.45), 0), 1);
  const lit = Math.round(p * words.length);
  words.forEach((w, i) => w.classList.toggle("lit", i < lit));
}
addEventListener("scroll", () => {
  if (statementTicking || REDUCED) return;
  statementTicking = true;
  requestAnimationFrame(() => { lightWords(); statementTicking = false; });
}, { passive: true });
lightWords();

// Belt and braces: if the page loads already scrolled (an anchor link) and the
// observer hasn’t fired yet, reveal whatever is already on screen.
addEventListener("load", () => {
  lightWords();
  requestAnimationFrame(() => {
    document.querySelectorAll(".reveal:not(.in)").forEach(el => {
      const r = el.getBoundingClientRect();
      if (r.top < innerHeight && r.bottom > 0) el.classList.add("in");
    });
  });
});

/* ────────────────────────────────────────────────────────────
   6 · Themes — real palettes, live preview
   ──────────────────────────────────────────────────────────── */
const stage = document.getElementById("themeStage");
const stageCode = document.getElementById("stageCode");
const stageName = document.getElementById("stageName");
const themeGrid = document.getElementById("themeGrid");

function esc(s) {
  return s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
}

// A small Swift snippet that exercises every token colour.
// Each line is a list of [class, text] pairs.
const SNIPPET = [
  [["tok-com", "// The editor, wearing your theme"]],
  [["tok-kw", "struct "], ["tok-typ", "Document"], ["", " {"]],
  [["tok-kw", "    var "], ["", "lineCount = "], ["tok-num", "42_000"]],
  [["tok-kw", "    var "], ["", "greeting = "], ["tok-str", "\"Hello, Mac.\""]],
  [["", ""]],
  [["tok-kw", "    func "], ["tok-fn", "highlight"], ["", "(_ text: "], ["tok-typ", "Substring"], ["", ") -> "], ["tok-typ", "Bool"], ["", " {"]],
  [["tok-kw", "        return "], ["", "text."], ["tok-fn", "hasPrefix"], ["", "("], ["tok-str", "\"swift\""], ["", ")"]],
  [["", "    }"]],
  [["", "}"]],
].map(pairs => pairs.map(([cls, text]) =>
  cls ? `<span class="${cls}">${esc(text)}</span>` : esc(text)).join("")).join("\n");

stageCode.innerHTML = SNIPPET;

function hex(h) {
  h = h.replace("#", "");
  if (h.length === 3) h = [...h].map(c => c + c).join("");
  return [0, 2, 4].map(i => parseInt(h.slice(i, i + 2), 16));
}
function mix(a, b, t) {
  const A = hex(a), B = hex(b);
  return "#" + A.map((v, i) => Math.round(v + (B[i] - v) * t)
    .toString(16).padStart(2, "0")).join("");
}
const shade = (hexColor, amt) =>
  "#" + hex(hexColor).map(v =>
    Math.max(0, Math.min(255, v + amt)).toString(16).padStart(2, "0")).join("");
const rgba = (hexColor, a) => `rgba(${hex(hexColor).join(",")},${a})`;

/* The page's own tokens, derived from an editor palette.

   A palette gives a canvas and five text colours, none of which is a
   headline colour: a code foreground is deliberately a step short of full
   contrast, and a page set entirely in it reads as washed out. So the ink is
   the foreground pushed the rest of the way — towards white on a dark
   palette, towards black on a light one — and the copy colour is the
   foreground as the theme actually wrote it. */
function pageTokens(t) {
  const toward = t.dark ? "#ffffff" : "#000000";
  return {
    "--paper": t.bg,
    "--panel": shade(t.bg, t.dark ? 10 : -8),
    "--ink": mix(t.fg, toward, 0.45),
    "--muted": t.fg,
    "--faint": mix(t.fg, t.bg, 0.42),
    "--line": t.dark ? "rgba(255,255,255,.12)" : "rgba(0,0,0,.10)",
    "--lift": t.dark ? "rgba(0,0,0,.6)" : "rgba(0,0,0,.16)",
    "--rim": t.dark ? "rgba(255,255,255,.24)" : "rgba(0,0,0,.18)",
    "--onink": t.bg,
    // The ambient pools take the palette's own accents. Faint enough to read
    // as light rather than as colour — a dark page needs more of it than a
    // light one before anything shows at all.
    "--glow-a": rgba(t.kw, t.dark ? 0.16 : 0.09),
    "--glow-b": rgba(t.fn, t.dark ? 0.12 : 0.07),
  };
}

const root = document.documentElement;
let wornTheme = null;

function wearTheme(t) {
  if (wornTheme === t.id) return;
  wornTheme = t.id;
  const tokens = pageTokens(t);
  for (const [name, value] of Object.entries(tokens)) root.style.setProperty(name, value);
}

/** Hand the page back to its own ink-on-paper palette. */
function undressPage() {
  if (wornTheme === null) return;
  wornTheme = null;
  for (const name of Object.keys(pageTokens(THEMES[0]))) root.style.removeProperty(name);
}

function applyTheme(t, index) {
  stage.style.setProperty("--stage-bg", t.bg);
  stage.style.setProperty("--stage-chrome-bg", shade(t.bg, t.dark ? 8 : -6));
  stage.style.setProperty("--stage-edge", t.dark ? "rgba(255,255,255,.07)" : "rgba(0,0,0,.08)");
  stage.style.setProperty("--stage-dot", t.dark ? "rgba(255,255,255,.14)" : "rgba(0,0,0,.12)");
  stage.style.setProperty("--stage-fg", t.fg);
  stage.style.setProperty("--stage-muted", mix(t.fg, t.bg, 0.5));
  stage.style.setProperty("--stage-kw", t.kw);
  stage.style.setProperty("--stage-str", t.str);
  stage.style.setProperty("--stage-num", t.num);
  stage.style.setProperty("--stage-fn", t.fn);
  // The app gives types their own role; these palettes carry four token
  // colours, so a type borrows the function colour rather than inventing one.
  stage.style.setProperty("--stage-typ", t.fn);
  stage.style.setProperty("--stage-com", mix(t.fg, t.bg, 0.5));

  stageName.textContent = t.name;
  themeName.textContent = t.name;
  themeKind.textContent = t.dark ? "Dark" : "Light";
  themeIndex.textContent = String(index + 1).padStart(2, "0");
  swatches.forEach((sw, i) =>
    sw.setAttribute("aria-selected", i === index ? "true" : "false"));

  wearTheme(t);
}

const themeName = document.getElementById("themeName");
const themeKind = document.getElementById("themeKind");
const themeIndex = document.getElementById("themeIndex");
const themesScroller = document.getElementById("themesScroller");

/* One band of scroll per palette, plus a viewport for the pinned pane to sit
   still in. A custom property rather than the height itself: an inline height
   would outrank the `height: auto` the unpinned fallback needs. */
const THEME_BAND_VH = 55;
themesScroller?.style.setProperty(
  "--themes-height", `calc(100vh + ${THEMES.length * THEME_BAND_VH}vh)`);

const swatches = THEMES.map((t, i) => {
  const sw = document.createElement("button");
  sw.type = "button";
  sw.className = "theme-swatch";
  sw.setAttribute("role", "tab");
  sw.setAttribute("aria-selected", "false");
  sw.setAttribute("aria-label", t.name);
  sw.title = t.name;
  sw.style.background = t.bg;
  sw.innerHTML = [t.kw, t.str, t.fn, t.num]
    .map(c => `<i style="background:${c}"></i>`).join("");
  sw.addEventListener("click", () => goToTheme(i));
  themeGrid.appendChild(sw);
  return sw;
});

/** Scroll to the band that owns a theme, so the pointer and the scroll
    position never end up telling different stories. Where the pinning is off,
    there is no band to scroll to and the theme is simply applied. */
function goToTheme(i) {
  const travel = themesScroller.getBoundingClientRect().height - innerHeight;
  if (travel <= 0 || REDUCED) { applyTheme(THEMES[i], i); return; }
  const top = themesScroller.offsetTop + ((i + 0.5) / THEMES.length) * travel;
  scrollTo({ top, behavior: "smooth" });
}

function paintThemes() {
  if (!themesScroller) return;
  const rect = themesScroller.getBoundingClientRect();

  // Above the section, the page is its own again.
  if (rect.top > innerHeight) { undressPage(); return; }

  const travel = rect.height - innerHeight;
  const p = travel > 0 ? Math.min(Math.max(-rect.top / travel, 0), 1) : 0;
  const i = Math.min(THEMES.length - 1, Math.floor(p * THEMES.length));
  applyTheme(THEMES[i], i);
}

applyTheme(THEMES[0], 0);
undressPage();               // …but don't tint the page until the section arrives

/* ────────────────────────────────────────────────────────────
   First paint. Down here because onScroll touches every section
   above, and each of them has to exist before it runs.
   ──────────────────────────────────────────────────────────── */
onScroll();
paintFaces();
paintThemes();
paintProgress();
