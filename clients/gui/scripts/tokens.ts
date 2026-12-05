// Generate `src/tokens.css` and `src/mark.ts` in the desktop app and the console, the
// documentation's palette (`docs/assets/afterglow.css` at the repository root) and the
// site home page's four themes (`homepage/themes.css`, and the same file for the plane's
// own pages in `apps/troupe_plane/priv/static/`), from `docs/design/themes/*.tokens.json`.
//
//   pnpm tokens
//
// The design files are the source of truth for every colour, radius and duration in
// the product. Copying them into a stylesheet by hand is how a design system stops
// being one, so they are generated and the generated file is committed.
// `pnpm tokens:check` fails if it is stale, which is what CI runs.
//
// Four themes, one contract. Every theme file exposes *exactly* the same token names;
// a theme swaps values and nothing else. That is enforced here rather than trusted: a
// theme that has grown or lost a token fails the build, because a component that reads
// `--waiting-solid` must get an answer in all four. The structure — type, space, radii,
// borders, strokes, motion, sizes, the mark — is one design rather than a theme's to vary, so
// every file carries the same copy and a file that drifts fails the build too.
//
// The output is keyed on two attributes on the document root, which are separate
// questions and are never merged into one:
//
//   data-theme="afterglow" | "signal" | "footlight" | "limelight"    which palette
//   data-mode="light" | "dark" | absent                              absent means follow the system
//
// Selectors are attribute-only — `[data-theme="x"]`, not `:root[data-theme="x"]` — so a
// nested element can carry a theme of its own. That is what makes the live previews on
// the Appearance screen real rather than swatches: each card is a subtree in its theme.

import { readFileSync, readdirSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

interface Themed {
  dark: string;
  light: string;
}

type Mode = "dark" | "light";

const root = fileURLToPath(new URL("..", import.meta.url));
const themeDir = `${root}docs/design/themes`;

/** Afterglow ships as the default: it is the app's design (issue #52), the others are palettes on it. */
const DEFAULT_THEME = "afterglow";

const themes = readdirSync(themeDir)
  .filter((f) => f.endsWith(".tokens.json"))
  .map((f) => ({ id: f.replace(".tokens.json", ""), tokens: JSON.parse(readFileSync(`${themeDir}/${f}`, "utf8")) as Record<string, any> }))
  .sort((a, b) => (a.id === DEFAULT_THEME ? -1 : b.id === DEFAULT_THEME ? 1 : a.id.localeCompare(b.id)));

if (!themes.some((t) => t.id === DEFAULT_THEME)) throw new Error(`no ${DEFAULT_THEME}.tokens.json in docs/design/themes`);

/** Collects `--name: value` lines for one pass over one theme. */
class Sheet {
  readonly lines: string[] = [];
  constructor(private readonly mode: Mode | null) {}

  put(name: string, value: Themed | string | undefined): void {
    if (value === undefined) return;
    const resolved = typeof value === "string" ? value : this.mode ? value[this.mode] : undefined;
    if (resolved === undefined) return;
    this.lines.push(`  --${name}: ${resolved};`);
  }

  blank(): void {
    this.lines.push("");
  }
}

/** The first of `choices` that is not the reserved colour, in each mode. */
function notReserved(choices: Themed[], reserved: Themed): Themed {
  const pick = (mode: Mode): string => (choices.find((t) => t[mode].toLowerCase() !== reserved[mode].toLowerCase()) ?? choices[0]!)[mode];
  return { dark: pick("dark"), light: pick("light") };
}

/** The colours. Everything here changes with the theme; nothing else does. */
function colours(tokens: Record<string, any>, mode: Mode): string[] {
  const s = new Sheet(mode);
  const c = tokens["color"];

  for (const [k, v] of Object.entries(c.bg)) s.put(k === "scrim" ? "scrim" : `bg-${k}`, v as Themed);
  s.blank();
  // `link` and `linkHover` live under `text` in the design file but read better on
  // their own, so they are emitted once, below, rather than twice under two names.
  for (const [k, v] of Object.entries(c.text)) {
    if (k === "link" || k === "linkHover") continue;
    s.put(`text-${k}`, v as Themed);
  }
  s.put("link", c.text.link);
  s.put("link-hover", c.text.linkHover);
  s.put("accent", c.accent);
  s.blank();
  s.put("border-hairline", c.border.hairline);
  s.put("border-strong", c.border.strong);
  s.put("focus", c.border.focus);
  s.put("divider", c.border.divider);
  // Derived, not a theme's own: the light that is not a status, for a frame's label, a
  // heading and a list marker in rendered output (issue #474). The focus ring's colour,
  // or the link's where the focus ring is the reserved colour, which means one thing
  // (Limelight's lime): the choice the TUI's accent role makes from the same files
  // (`mix troupe.palette`), so the two clients agree.
  s.put("frame-accent", notReserved([c.border.focus, c.text.link], c.status.waiting.fg));
  s.blank();

  // Status: `fg`, `bg`, `border`, and the two extras the reserved colour alone carries.
  for (const [status, body] of Object.entries<any>(c.status)) {
    s.put(`${status}-fg`, body.fg);
    s.put(`${status}-bg`, body.bg);
    s.put(`${status}-bd`, body.border);
    if (body.solid) s.put(`${status}-solid`, body.solid);
    if (body.glow) s.put(`${status}-glow`, body.glow);
  }
  s.blank();

  s.put("diff-add-bg", c.diff.addedBg);
  s.put("diff-add-fg", c.diff.addedText);
  s.put("diff-add-mark", c.diff.addedMarker);
  s.put("diff-del-bg", c.diff.removedBg);
  s.put("diff-del-fg", c.diff.removedText);
  s.put("diff-del-mark", c.diff.removedMarker);
  s.put("diff-ctx", c.diff.contextText);
  s.put("diff-gutter-bg", c.diff.gutterBg);
  s.put("diff-gutter-fg", c.diff.gutterText);
  s.put("diff-hunk", c.diff.hunkHeader);
  s.blank();

  for (let i = 1; i <= 6; i++) s.put(`p${i}`, c.person[String(i)]);
  s.put("p-self", c.person.self);
  s.put("p-agent", c.person.agent);
  s.blank();

  for (const [k, v] of Object.entries<any>(tokens["shadow"])) {
    if (k === "none" || k === "$note" || k === "note") continue;
    s.put(`sh-${k}`, { dark: v.dark, light: v.light });
  }

  return s.lines;
}

/** `bodyStrong` reads as `--t-body-strong`, the way the rest of the sheet is named. */
const kebab = (name: string) => name.replace(/[A-Z]/g, (ch) => `-${ch.toLowerCase()}`);

/**
 * Everything a theme is not allowed to touch: type, space, radii, borders, strokes, motion,
 * sizes, breakpoints. Emitted once, from the default theme's file, because all four
 * carry identical values and a difference here would be a redesign, not a theme.
 */
function structure(tokens: Record<string, any>): string[] {
  const s = new Sheet(null);
  const type = tokens["typography"];

  for (const [k, v] of Object.entries<any>(type.family)) s.put(`font-${k}`, v.value);
  s.blank();
  // Each type role as one `font` shorthand, so a component sets `font: var(--t-micro)`
  // and gets the family, weight, size and line height the design file gave that role.
  // Tracking cannot ride in the shorthand, so a role that has any gets its own token.
  for (const [k, v] of Object.entries<any>(type.role)) {
    s.put(`t-${kebab(k)}`, `${v.weight} ${v.size}/${v.lineHeight} var(--font-${v.family})`);
  }
  for (const [k, v] of Object.entries<any>(type.role)) {
    if (v.letterSpacing && v.letterSpacing !== "0") s.put(`tracking-${kebab(k)}`, v.letterSpacing);
  }
  for (const [k, v] of Object.entries<any>(type.measure)) s.put(`measure-${k}`, v.value);
  s.blank();
  for (const [k, v] of Object.entries<string>(tokens["space"])) {
    if (k.startsWith("$")) continue;
    s.put(`space-${k}`, v);
  }
  s.blank();
  for (const [k, v] of Object.entries<string>(tokens["radius"])) {
    if (k.startsWith("$") || k === "note") continue;
    s.put(`radius-${k}`, v);
  }
  s.blank();
  for (const [k, v] of Object.entries<string>(tokens["border"])) {
    if (k.startsWith("$") || k === "note") continue;
    s.put(`bw-${k}`, v);
  }
  s.blank();
  // SVG strokes in user units, for a drawing's dashes and a glyph's lines, and the mask's
  // own weights, so a drawing in CSS reads them rather than writing numbers in place.
  for (const [k, v] of Object.entries<string>(tokens["stroke"])) {
    if (k.startsWith("$")) continue;
    s.put(`stroke-${kebab(k)}`, v);
  }
  const mk = tokens["mark"];
  for (const [k, v] of Object.entries<string>(mk.strokeWidth)) s.put(`mark-stroke-${k}`, v);
  s.put("mark-stroke-seam", mk.seam.strokeWidth);
  s.blank();
  for (const [k, v] of Object.entries<string>(tokens["motion"].duration)) s.put(`dur-${k}`, v);
  for (const [k, v] of Object.entries<string>(tokens["motion"].easing)) s.put(`ease-${k}`, v);
  s.blank();
  s.put("touch-target", tokens["size"].touchTarget.value);
  s.put("rail-width", tokens["size"].railWidth);
  s.put("backstage-width", tokens["size"].backstageWidth);
  s.put("composer-min-height", tokens["size"].composerMinHeight);
  for (const [k, v] of Object.entries<string>(tokens["size"].avatar)) s.put(`avatar-${k}`, v);
  s.put("mark-display", tokens["size"].markDisplay);
  s.put("mark-monument", tokens["size"].markMonument);
  s.put("mark-narrow", tokens["size"].markNarrow.value);
  s.put("approval-diff-width", tokens["size"].approvalDiffWidth.value);
  s.put("approval-answers-width", tokens["size"].approvalAnswersWidth.value);
  s.put("diagram-min-width", tokens["size"].diagramMinWidth.value);
  s.blank();
  for (const [k, v] of Object.entries<any>(tokens["breakpoint"])) s.put(`bp-${k}`, v.value);

  return s.lines;
}

const trim = (lines: string[]) => lines.join("\n").replace(/\n{3,}/g, "\n\n").replace(/^\n+|\n+$/g, "");
const indent = (text: string, by = "  ") =>
  text
    .split("\n")
    .map((l) => (l ? `${by}${l}` : l))
    .join("\n");

// One contract, checked. Two themes that disagree about which tokens exist would leave
// a component reading a variable that resolves to nothing in one of them, and a missing
// colour is invisible until it is on someone's screen.
const contract = new Set(colours(themes[0]!.tokens, "dark").map((l) => l.trim().split(":")[0]));
for (const theme of themes.slice(1)) {
  for (const mode of ["dark", "light"] as const) {
    const names = new Set(colours(theme.tokens, mode).map((l) => l.trim().split(":")[0]));
    const missing = [...contract].filter((n) => n && !names.has(n));
    const extra = [...names].filter((n) => n && !contract.has(n));
    if (missing.length || extra.length) {
      throw new Error(
        `${theme.id} (${mode}) breaks the token contract: ${missing.length ? `missing ${missing.join(", ")}` : ""}` +
          `${extra.length ? ` extra ${extra.join(", ")}` : ""}. A theme that needs a new token name is a redesign, not a theme.`,
      );
    }
  }
}

const base = themes.find((t) => t.id === DEFAULT_THEME)!;

// The structure is emitted from the default theme alone, so the copies the other files
// carry would drift unnoticed if nothing read them. Comparing them is cheap; a theme
// file that disagrees about the type scale is a redesign hiding in a palette.
const STRUCTURE = ["typography", "space", "radius", "border", "stroke", "motion", "breakpoint", "zIndex", "size", "mark"];
for (const theme of themes) {
  for (const key of STRUCTURE) {
    if (JSON.stringify(theme.tokens[key]) !== JSON.stringify(base.tokens[key])) {
      throw new Error(`${theme.id} carries its own \`${key}\`: the structure is one design, and only ${DEFAULT_THEME}.tokens.json may change it.`);
    }
  }
}

const blocks = themes.map((theme) => {
  const meta = theme.tokens["$meta"];
  const dark = trim(colours(theme.tokens, "dark"));
  const light = trim(colours(theme.tokens, "light"));
  return `/* ${meta.name} — ${meta.description} */
[data-theme="${theme.id}"] {
${dark}

  color-scheme: dark;
}

[data-theme="${theme.id}"][data-mode="light"] {
${light}

  color-scheme: light;
}

@media (prefers-color-scheme: light) {
  [data-theme="${theme.id}"]:not([data-mode="dark"]) {
${indent(light)}

    color-scheme: light;
  }
}`;
});

const css = `/* Generated from docs/design/themes/*.tokens.json by scripts/tokens.ts. Do not edit by
   hand: run \`pnpm tokens\` instead. The design files are the source of truth for every
   colour, radius and duration in the product.

   Four themes, one contract. Every theme exposes exactly the same token names, so a
   component reads \`--waiting-solid\` and never a hex, and never branches on a theme.
   The structure — type, space, radii, borders, strokes, motion, sizes — is one design, emitted
   once from the default theme's file; the others carry the same copy.

   Two attributes on the document root, because they are two questions:

     data-theme  which palette — ${themes.map((t) => t.id).join(", ")}
     data-mode   light, dark, or absent for "follow the system"

   The selectors are attribute-only rather than \`:root[...]\`, so any subtree can carry a
   theme of its own — which is how the Appearance screen previews a theme you are not
   using yet. \`:root\` below is the floor: ${DEFAULT_THEME} in dark, for the instant before
   anything has set an attribute. */

:root {
${trim(structure(base.tokens))}
}

/* The floor. index.html ships data-theme="${DEFAULT_THEME}" on <html>, so this is only ever
   reached by a document that lost the attribute. */
:root {
${trim(colours(base.tokens, "dark"))}

  color-scheme: dark;
}

${blocks.join("\n\n")}
`;

// The same file into each app that draws in it: the desktop app, and the console, which
// shares the design and nothing else of the desktop app's, so it gets its own copy rather
// than an import across the two.
const APPS = ["apps/desktop", "apps/console"];

for (const app of APPS) writeFileSync(`${root}${app}/src/tokens.css`, css);

// The documentation pages draw in the product's default palette too, so the reference
// looks like the app it is about. MkDocs Material switches its two schemes with
// `data-md-color-scheme` on the body, `default` light and `slate` dark, so the default
// theme's two modes are emitted under those, with the same names the apps use. Only the
// colours: the docs keep their own type and structure. The homepage has its own output.
const site = `/* Generated from clients/gui/docs/design/themes/${DEFAULT_THEME}.tokens.json by
   clients/gui/scripts/tokens.ts. Do not edit by hand: run \`pnpm tokens\` in clients/gui.
   The product's default palette, for the documentation pages, under the theme's two
   colour schemes. */

[data-md-color-scheme="default"] {
${trim(colours(base.tokens, "light"))}
}

[data-md-color-scheme="slate"] {
${trim(colours(base.tokens, "dark"))}
}
`;
writeFileSync(`${root}../../docs/assets/afterglow.css`, site);

// The site's home page (`homepage/` at the repository root) wears all four themes, both
// modes, and is switched by a reader with no script: plain radio inputs whose ids are below,
// read with `:has()`. So the blocks are keyed on which radio is checked rather than on
// attributes a script would set. An attribute-only branch stays in each block, as in the
// apps' file, so a subtree with `data-theme` draws in its theme: the switcher's masks.
//
//   #theme-<id>   which palette; the page ships with the default theme's checked
//   #mode-dark    dark
//   #mode-light   light; with neither checked the page follows the system
//
// Each `:has()` sits in an `:is()` list, which a browser without `:has()` reads past rather
// than dropping the whole rule, so there the page is the default theme in the system's mode.
//
// One derived colour the apps do not need: `--home-link`, the link drawn in the text's
// colour wherever the theme's link is its reserved colour (Afterglow's pink), so the
// reserved colour keeps its one job on the page; elsewhere it is the theme's link.
function homeColours(tokens: Record<string, any>, mode: Mode): string[] {
  const c = tokens["color"];
  const reserved = String(c.status.waiting.fg[mode]).toLowerCase();
  const isReserved = String(c.text.link[mode]).toLowerCase() === reserved;
  const s = new Sheet(mode);
  s.put("home-link", isReserved ? c.text.primary : c.text.link);
  s.put("home-link-hover", isReserved ? c.text.primary : c.text.linkHover);
  return [...colours(tokens, mode), "", ...s.lines];
}

const homeBlocks = themes.map((theme) => {
  const meta = theme.tokens["$meta"];
  const id = theme.id;
  const on = `:root:has(#theme-${id}:checked)`;
  return `/* ${meta.name} */
:is(${on}, [data-theme="${id}"]) {
${trim(homeColours(theme.tokens, "dark"))}

  color-scheme: dark;
}

:is(${on}:has(#mode-light:checked), :root:has(#mode-light:checked) [data-theme="${id}"]) {
${trim(homeColours(theme.tokens, "light"))}

  color-scheme: light;
}

@media (prefers-color-scheme: light) {
  :is(${on}:not(:has(#mode-dark:checked)), :root:not(:has(#mode-dark:checked)) [data-theme="${id}"]) {
${indent(trim(homeColours(theme.tokens, "light")))}

    color-scheme: light;
  }
}`;
});

const home = `/* Generated from clients/gui/docs/design/themes/*.tokens.json by clients/gui/scripts/tokens.ts.
   Do not edit by hand: run \`pnpm tokens\` in clients/gui.

   The home page's tokens: the apps' structure, and every theme in both modes, switched by
   radio inputs in the page (#theme-<id>, #mode-dark, #mode-light) through \`:has()\`, so
   the switch needs no script. Themes: ${themes.map((t) => t.id).join(", ")}. */

:root {
${trim(structure(base.tokens))}
}

/* The floor: the default theme, following the system, before any radio is read. */
:root {
${trim(homeColours(base.tokens, "dark"))}

  color-scheme: dark;
}

@media (prefers-color-scheme: light) {
  :root {
${indent(trim(homeColours(base.tokens, "light")))}

    color-scheme: light;
  }
}

${homeBlocks.join("\n\n")}
`;
writeFileSync(`${root}../../homepage/themes.css`, home);

// The plane's own pages (`/`, `/docs`, and `/admin` on a plane without the console) wear
// the homepage's design and switch the same way, so they get the same file, byte for byte,
// in the plane's static files: the plane's image is built without `homepage/`, and this is
// the one generator of both copies.
writeFileSync(`${root}../../apps/troupe_plane/priv/static/themes.css`, home);

// The mask, as data. The brand is one silhouette drawn by one component, so the
// geometry is generated out of the design file too rather than retyped into a `<path>`
// where nobody would ever notice it drifting. It is not a colour and never changes
// between themes, so it comes from the default theme's file alone.
const m = base.tokens["mark"] as Record<string, any>;
const mark = `// Generated from docs/design/themes/${DEFAULT_THEME}.tokens.json by scripts/tokens.ts. Do not
// edit by hand: run \`pnpm tokens\`.
//
// ${m["$note"]}
//
// The rules that go with it, from the design file:
${(m["rules"] as string[]).map((r) => `//   - ${r}`).join("\n")}

export const MARK = {
  viewBox: ${JSON.stringify(m["viewBox"])},
  path: ${JSON.stringify(m["path"])},
  eyeLeft: ${JSON.stringify(m["eyeLeft"])},
  eyeRight: ${JSON.stringify(m["eyeRight"])},
  seam: ${JSON.stringify(m["seam"].path)},
  /** ${m["seam"].description} */
  seamMinSize: ${parseInt(m["seam"].minSize, 10)},
  seamStroke: ${JSON.stringify(m["seam"].strokeWidth)},
  stroke: { lg: ${JSON.stringify(m["strokeWidth"].lg)}, md: ${JSON.stringify(m["strokeWidth"].md)}, sm: ${JSON.stringify(m["strokeWidth"].sm)} },
  lightDirection: ${JSON.stringify(m["lightDirection"])},
} as const;
`;
for (const app of APPS) writeFileSync(`${root}${app}/src/mark.ts`, mark);

console.log(
  `wrote src/tokens.css (${css.split("\n").length} lines, ${themes.length} themes, default ${DEFAULT_THEME}) and src/mark.ts in ${APPS.join(" and ")}`,
);
