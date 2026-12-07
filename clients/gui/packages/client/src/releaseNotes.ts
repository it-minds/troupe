// A release's notes, as a file: `docs/releases/<version>.md`, one per release, written in
// the release's pull request. The file reads as it stands on GitHub and is the release
// page's text; the desktop app and the console carry every one, generated into
// `releaseNotes.data.ts` by `pnpm release-notes`, so "What's new" needs no network.
//
// The format is small on purpose (docs/releases/README.md says it to an author):
//
//     ---
//     version: 0.53.0-beta
//     date: 2026-12-03
//     title: A few words naming the release
//     ---
//
//     An optional paragraph saying what the release is about.
//
//     ## New
//
//     - **A headline that says what is now true.** What it means for the reader, in a
//       sentence or two. (#1234)
//
// Every entry stands under one of six headings, which is its tag. The set is closed: a
// heading that is not one of them does not parse, and neither does anything else that is
// not an entry, so a file that parses is one every reader of it can draw.

import { versionOlder } from "./admin.js";
import { lastLineStart } from "./text.js";

/** The tags, in the order a file has its sections and a reader lists them. */
export const RELEASE_TAGS = ["new", "improved", "changed", "fixed", "security", "admin"] as const;

/** What an entry is: its tag says who it is for and whether there is anything to do. */
export type ReleaseTag = (typeof RELEASE_TAGS)[number];

/**
 * Each tag as it is written and said: the section's heading in the file, the chip's word,
 * and what belongs under it.
 */
export const RELEASE_TAG_WORDS: Record<ReleaseTag, { heading: string; label: string; says: string }> = {
  new: { heading: "New", label: "New", says: "Something you could not do before." },
  improved: { heading: "Improved", label: "Improved", says: "Something that was there and is better, with nothing to learn again." },
  changed: { heading: "Changed", label: "Changed", says: "Something that works differently now, or is gone." },
  fixed: { heading: "Fixed", label: "Fixed", says: "Something that was wrong and is right." },
  security: { heading: "Security", label: "Security", says: "Something that closes a way to do harm." },
  admin: { heading: "Before you upgrade", label: "Before you upgrade", says: "What an administrator does or knows before upgrading a plane." },
};

/** One thing a release carries. */
export interface ReleaseEntry {
  tag: ReleaseTag;
  /** What is now true, in a few words: the entry's bold opening, without its last full stop. */
  headline: string;
  /** The rest, as inline Markdown (bold, emphasis, code, links); empty where the headline says it all. */
  detail: string;
  /** The issues or pull requests it names at its end. */
  refs: number[];
}

/** One release's notes. */
export interface ReleaseNotes {
  version: string;
  /** The day it was released, `YYYY-MM-DD`. */
  date: string;
  title: string;
  /** The paragraph under the head; empty for none. */
  summary: string;
  entries: ReleaseEntry[];
}

/** A file that is not a release's notes: every finding, each with its line. */
export class ReleaseNotesError extends Error {
  constructor(readonly findings: string[]) {
    super(findings.join("\n"));
    this.name = "ReleaseNotesError";
  }
}

const VERSION = /^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$/;
const HEADINGS = new Map<string, ReleaseTag>(RELEASE_TAGS.map((tag) => [RELEASE_TAG_WORDS[tag].heading, tag]));
const REFS = /\s*\((#\d+(?:,\s*#\d+)*)\)$/;
const HEADLINE = /^\*\*(.+?)\*\*(?:\s+|$)/;

function realDate(text: string): boolean {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(text)) return false;
  const at = new Date(`${text}T00:00:00Z`);
  return !Number.isNaN(at.getTime()) && at.toISOString().startsWith(text);
}

function entryOf(tag: ReleaseTag, text: string, at: string, findings: string[]): ReleaseEntry | null {
  let rest = text.trim();
  const refs: number[] = [];
  const named = REFS.exec(rest);
  if (named) {
    for (const ref of named[1]!.split(",")) refs.push(Number(ref.trim().slice(1)));
    rest = rest.slice(0, named.index).trim();
  }
  const head = HEADLINE.exec(rest);
  if (!head) {
    findings.push(`${at}: an entry opens with its headline in bold, as \`- **What is now true.** The rest.\``);
    return null;
  }
  const headline = head[1]!.trim().replace(/\.$/, "");
  if (headline === "") {
    findings.push(`${at}: the entry's headline is empty`);
    return null;
  }
  return { tag, headline, detail: rest.slice(head[0].length).trim(), refs };
}

/**
 * Read one release's notes. `name` is the file's name, held to the version inside it.
 * Throws a `ReleaseNotesError` naming every line that is not the format's.
 */
export function parseReleaseNotes(text: string, name?: string): ReleaseNotes {
  const lines = text.replace(/\r\n/g, "\n").split("\n");
  const at = (i: number): string => `${name ?? "notes"}:${i + 1}`;
  const findings: string[] = [];
  const meta: Record<string, string> = {};
  let i = 0;

  if (lines[0] !== "---") throw new ReleaseNotesError([`${at(0)}: the file opens with \`---\` and its version, date and title`]);
  for (i = 1; i < lines.length && lines[i] !== "---"; i += 1) {
    const field = /^([a-z]+):\s*(.*)$/.exec(lines[i]!);
    if (!field) findings.push(`${at(i)}: \`${lines[i]}\` is not a \`key: value\` line of the head`);
    else if (!["version", "date", "title"].includes(field[1]!)) findings.push(`${at(i)}: \`${field[1]}\` is not a field of the head (version, date, title)`);
    else if (field[1]! in meta) findings.push(`${at(i)}: \`${field[1]}\` is there twice`);
    else meta[field[1]!] = field[2]!.trim().replace(/^"(.*)"$/, "$1");
  }
  if (i >= lines.length) throw new ReleaseNotesError([...findings, `${at(0)}: the head is not closed with \`---\``]);

  const version = meta["version"] ?? "";
  const date = meta["date"] ?? "";
  const title = meta["title"] ?? "";
  if (!VERSION.test(version)) findings.push(`${at(0)}: \`version\` is a release's version, as 0.53.0-beta`);
  else if (name && name !== `${version}.md`) findings.push(`${at(0)}: the file is named for its version: ${version}.md, not ${name}`);
  if (!realDate(date)) findings.push(`${at(0)}: \`date\` is the day of the release, as 2026-12-03`);
  if (title === "" || title.length > 80) findings.push(`${at(0)}: \`title\` is a few words naming the release, at most 80 characters`);

  const summary: string[] = [];
  const entries: ReleaseEntry[] = [];
  const seen: ReleaseTag[] = [];
  let tag: ReleaseTag | null = null;
  let open: { text: string; line: number } | null = null;
  let counted = 0;
  const close = (): void => {
    if (open && tag) {
      const entry = entryOf(tag, open.text, at(open.line), findings);
      if (entry) entries.push(entry);
      counted += 1;
    }
    open = null;
  };
  const closeSection = (line: number): void => {
    close();
    if (tag && counted === 0) findings.push(`${at(line)}: the section before this line has no entry`);
    counted = 0;
  };

  for (i += 1; i < lines.length; i += 1) {
    const line = lines[i]!;
    if (line.trim() === "") {
      if (!tag && summary.length > 0 && summary[summary.length - 1] !== "") summary.push("");
      continue;
    }
    const heading = /^## (.+)$/.exec(line);
    if (heading) {
      closeSection(i);
      const next = HEADINGS.get(heading[1]!.trim()) ?? null;
      if (!next) {
        findings.push(`${at(i)}: \`${heading[1]}\` is not a tag's heading (${[...HEADINGS.keys()].join(", ")})`);
        tag = null;
        continue;
      }
      if (seen.includes(next)) findings.push(`${at(i)}: \`${heading[1]}\` is there twice`);
      else if (seen.length > 0 && RELEASE_TAGS.indexOf(next) < RELEASE_TAGS.indexOf(seen[seen.length - 1]!)) {
        findings.push(`${at(i)}: the sections come in the order ${[...HEADINGS.keys()].join(", ")}`);
      }
      seen.push(next);
      tag = next;
      continue;
    }
    if (line.startsWith("#")) {
      findings.push(`${at(i)}: the only headings are the tags', written \`## New\``);
      continue;
    }
    if (line.startsWith("- ")) {
      close();
      if (!tag) findings.push(`${at(i)}: an entry stands under a tag's heading`);
      open = { text: line.slice(2), line: i };
      continue;
    }
    if (open && /^ {2}\S/.test(line)) {
      open.text += ` ${line.trim()}`;
      continue;
    }
    if (!tag && seen.length === 0 && !/^\s/.test(line)) {
      summary.push(line.trim());
      continue;
    }
    findings.push(`${at(i)}: this line is neither an entry (\`- \`) nor the rest of one (two spaces in)`);
  }
  closeSection(lines.length - 1);
  if (seen.length === 0) findings.push(`${at(0)}: the notes have no section`);

  const paragraphs = summary.join("\n").trim().split(/\n\n+/).filter(Boolean);
  if (paragraphs.length > 1) findings.push(`${at(0)}: the summary is one paragraph`);
  if (findings.length > 0) throw new ReleaseNotesError(findings);
  return { version, date, title, summary: (paragraphs[0] ?? "").replace(/\n/g, " "), entries };
}

/** A piece of an entry's inline Markdown. */
export type InlinePart = { kind: "text" | "strong" | "em" | "code"; text: string } | { kind: "link"; text: string; href: string };

/**
 * An entry's words as pieces to draw: `**bold**`, `*emphasis*`, `` `code` `` and `[links](https://…)`,
 * and everything else as written. A link that is not http(s) is its words alone.
 */
export function inlineParts(text: string): InlinePart[] {
  const parts: InlinePart[] = [];
  const next = {
    tick: firstFrom(text, (c) => c === "`"),
    star: firstFrom(text, (c) => c === "*"),
    bracket: firstFrom(text, (c) => c === "]"),
    hrefEnd: firstFrom(text, (c) => c === ")" || /\s/.test(c)),
  };
  let last = 0;
  let at = 0;
  while (at < text.length) {
    const found = inlineAt(text, at, next);
    if (!found) {
      at++;
      continue;
    }
    if (at > last) parts.push({ kind: "text", text: text.slice(last, at) });
    parts.push(found.part);
    last = at = found.end;
  }
  if (last < text.length) parts.push({ kind: "text", text: text.slice(last) });
  return parts;
}

type Finder = (from: number) => number;

/**
 * The first place at or after `from` where `is` holds, -1 for none. It keeps its last answer,
 * which holds for any later `from` up to it: asked with `from` going forward, as the reader
 * asks, it walks the text once however many times it is asked.
 */
function firstFrom(text: string, is: (c: string) => boolean): Finder {
  let askedFrom = Infinity;
  let found = -1;
  return (from) => {
    if (from < askedFrom || (found !== -1 && found < from)) {
      askedFrom = from;
      found = -1;
      for (let i = from; i < text.length; i++) {
        if (is(text[i]!)) {
          found = i;
          break;
        }
      }
    }
    return found;
  };
}

/**
 * The piece that starts at `at`, if one does, and where it ends: `` `code` ``, `**bold**`,
 * `[words](href)`, `*emphasis*`, tried in that order. Each runs to the first closing mark,
 * and a piece is never empty; emphasis does not open on a space.
 */
function inlineAt(
  text: string,
  at: number,
  next: { tick: Finder; star: Finder; bracket: Finder; hrefEnd: Finder },
): { part: InlinePart; end: number } | null {
  const c = text[at];
  if (c === "`") {
    const close = next.tick(at + 1);
    return close > at + 1 ? { part: { kind: "code", text: text.slice(at + 1, close) }, end: close + 1 } : null;
  }
  if (c === "[") {
    const close = next.bracket(at + 1);
    if (close <= at + 1 || text[close + 1] !== "(") return null;
    const stop = next.hrefEnd(close + 2);
    if (stop <= close + 2 || text[stop] !== ")") return null;
    const words = text.slice(at + 1, close);
    const href = text.slice(close + 2, stop);
    return { part: /^https?:\/\//.test(href) ? { kind: "link", text: words, href } : { kind: "text", text: words }, end: stop + 1 };
  }
  if (c !== "*") return null;
  if (text[at + 1] === "*") {
    const close = next.star(at + 2);
    return close > at + 2 && text[close + 1] === "*" ? { part: { kind: "strong", text: text.slice(at + 2, close) }, end: close + 2 } : null;
  }
  const first = text[at + 1];
  if (first === undefined || /\s/.test(first)) return null;
  const close = next.star(at + 2);
  return close < 0 ? null : { part: { kind: "em", text: text.slice(at + 1, close) }, end: close + 1 };
}

/** A version without its pre-release part: what a build that numbers itself `0.53.0` and notes named `0.53.0-beta` share. */
export function releaseCore(version: string): string {
  const core = version.trim().replace(/^v/, "");
  // From the first - or + on its last line, found by hand: a pattern for it is slow on a long run of them.
  const from = lastLineStart(core);
  for (let i = from; i < core.length; i++) if (core[i] === "-" || core[i] === "+") return core.slice(0, i);
  return core;
}

/** The notes of the release a build is, by its version; null where there are none. */
export function notesFor(releases: readonly ReleaseNotes[], version: string): ReleaseNotes | null {
  return releases.find((r) => r.version === version) ?? releases.find((r) => releaseCore(r.version) === releaseCore(version)) ?? null;
}

/**
 * Whether to say "What's new": the build has notes, and they are not the ones this install
 * last saw. `seen` is the version it kept, empty for an install that kept none.
 */
export function owesWhatsNew(releases: readonly ReleaseNotes[], version: string, seen: string): boolean {
  const notes = notesFor(releases, version);
  return notes !== null && releaseCore(seen) !== releaseCore(notes.version);
}

/**
 * The releases a build may show, newest first: its own and the ones before it. A build is
 * never shown the notes of a release it is not yet; one that numbers itself as no release
 * does (a development build) is shown them all.
 */
export function releasesUpTo(releases: readonly ReleaseNotes[], version: string): ReleaseNotes[] {
  const own = notesFor(releases, version)?.version ?? version;
  return [...releases].filter((r) => !versionOlder(own, r.version)).sort((a, b) => (versionOlder(a.version, b.version) ? 1 : versionOlder(b.version, a.version) ? -1 : 0));
}

/** A release's entries of one tag, or of every tag in the tags' order where none is asked. */
export function entriesBy(notes: ReleaseNotes, only: ReleaseTag | null = null): Array<{ tag: ReleaseTag; entries: ReleaseEntry[] }> {
  return RELEASE_TAGS.filter((tag) => only === null || tag === only)
    .map((tag) => ({ tag, entries: notes.entries.filter((e) => e.tag === tag) }))
    .filter((group) => group.entries.length > 0);
}

/** A release's day as a reader says it: 3 December 2026. */
export function releaseDay(date: string): string {
  const at = new Date(`${date}T00:00:00Z`);
  if (Number.isNaN(at.getTime())) return date;
  return at.toLocaleDateString("en-GB", { day: "numeric", month: "long", year: "numeric", timeZone: "UTC" });
}
