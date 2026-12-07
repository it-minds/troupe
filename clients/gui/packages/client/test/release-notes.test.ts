// A release's notes as a file (docs/releases/<version>.md): the format's reader, which
// refuses what is not the format's with the line it stands on; what a build shows of the
// releases it carries; and the check a release's pull request is held to, run here against
// the repository's own notes and against a bad file.

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { describe, it } from "node:test";
import { RELEASES, RELEASE_TAGS, RELEASE_TAG_WORDS, ReleaseNotesError, entriesBy, inlineParts, notesFor, owesWhatsNew, parseReleaseNotes, releaseDay, releasesUpTo } from "../src/index.js";
import type { ReleaseNotes } from "../src/index.js";

const good = `---
version: 0.53.0-beta
date: 2026-12-03
title: News, and what is new
---

What the release is about,
on two lines.

## New

- **News from your organisation.** A platform admin writes a message
  in the console. (#1148, #1144)
- **A second thing**

## Fixed

- **The list is not drawn twice.** It was. (#1294)

## Before you upgrade

- **One migration, \`news\`.** Additive.
`;

const findings = (text: string, name?: string): string[] => {
  try {
    parseReleaseNotes(text, name);
  } catch (e) {
    assert.ok(e instanceof ReleaseNotesError, String(e));
    return e.findings;
  }
  return [];
};

describe("a release's notes, read from its file", () => {
  it("reads the head, the summary, and every entry under its tag", () => {
    const notes = parseReleaseNotes(good, "0.53.0-beta.md");
    assert.deepEqual([notes.version, notes.date, notes.title], ["0.53.0-beta", "2026-12-03", "News, and what is new"]);
    assert.equal(notes.summary, "What the release is about, on two lines.");
    assert.deepEqual(notes.entries, [
      { tag: "new", headline: "News from your organisation", detail: "A platform admin writes a message in the console.", refs: [1148, 1144] },
      { tag: "new", headline: "A second thing", detail: "", refs: [] },
      { tag: "fixed", headline: "The list is not drawn twice", detail: "It was.", refs: [1294] },
      { tag: "admin", headline: "One migration, `news`", detail: "Additive.", refs: [] },
    ]);
    // Windows line endings are the same file.
    assert.deepEqual(parseReleaseNotes(good.replace(/\n/g, "\r\n")), notes);
  });

  it("has six tags, each with the heading a file writes and the word a chip says", () => {
    assert.deepEqual([...RELEASE_TAGS], ["new", "improved", "changed", "fixed", "security", "admin"]);
    assert.deepEqual(
      RELEASE_TAGS.map((t) => RELEASE_TAG_WORDS[t].heading),
      ["New", "Improved", "Changed", "Fixed", "Security", "Before you upgrade"],
    );
  });

  it("refuses an entry under no known tag, naming the line", () => {
    const bad = good.replace("## Fixed", "## Bugfixes");
    assert.deepEqual(findings(bad, "0.53.0-beta.md"), [
      "0.53.0-beta.md:16: `Bugfixes` is not a tag's heading (New, Improved, Changed, Fixed, Security, Before you upgrade)",
      "0.53.0-beta.md:18: an entry stands under a tag's heading",
    ]);
  });

  it("refuses a file that is not the format's, every finding at once", () => {
    assert.match(findings("# 0.53.0\n\n- a thing\n")[0]!, /opens with `---`/);
    assert.match(findings(good.replace("version: 0.53.0-beta", "version: next"))[0]!, /`version` is a release's version/);
    assert.match(findings(good, "0.54.0.md")[0]!, /named for its version: 0.53.0-beta.md, not 0.54.0.md/);
    assert.match(findings(good.replace("date: 2026-12-03", "date: 2026-02-31"))[0]!, /`date` is the day of the release/);
    assert.match(findings(good.replace("title: News, and what is new\n", ""))[0]!, /`title` is a few words/);
    assert.match(findings(good.replace("---\n\nWhat", "author: me\n---\n\nWhat"))[0]!, /`author` is not a field of the head/);
    assert.match(findings(good.replace("- **A second thing**", "- A second thing with no headline"))[0]!, /opens with its headline in bold/);
    assert.match(findings(good.replace("## Fixed", "## New"))[0]!, /`New` is there twice/);
    assert.match(findings(good.replace("## Fixed", "## Improved").replace("## New", "## Fixed"))[0]!, /come in the order/);
    assert.match(findings(good.replace("- **The list is not drawn twice.** It was. (#1294)\n", ""))[0]!, /has no entry/);
    assert.match(findings(good.replace("## Fixed", "### Fixed"))[0]!, /only headings are the tags'/);
    assert.match(findings(good.replace("  in the console.", "in the console."))[0]!, /neither an entry/);
    assert.match(findings(good.slice(0, good.indexOf("## New")))[0]!, /no section/);
    assert.equal(findings(good.replace("## Fixed", "## Bugfixes").replace("date: 2026-12-03", "date: soon")).length, 3);
  });

  it("gives an entry's words as pieces to draw, and a link only where it is http", () => {
    assert.deepEqual(inlineParts("Under **News**, on *Your triggers*, `me.news` and [the docs](https://example.com/a) or [not](javascript:x)."), [
      { kind: "text", text: "Under " },
      { kind: "strong", text: "News" },
      { kind: "text", text: ", on " },
      { kind: "em", text: "Your triggers" },
      { kind: "text", text: ", " },
      { kind: "code", text: "me.news" },
      { kind: "text", text: " and " },
      { kind: "link", text: "the docs", href: "https://example.com/a" },
      { kind: "text", text: " or " },
      { kind: "text", text: "not" },
      { kind: "text", text: "." },
    ]);
    assert.deepEqual(inlineParts("Plain."), [{ kind: "text", text: "Plain." }]);
  });
});

describe("what a build shows of the releases it carries", () => {
  const notes = (version: string): ReleaseNotes => ({ version, date: "2026-12-03", title: version, summary: "", entries: [] });
  const releases = [notes("0.53.0-beta"), notes("0.52.0-beta"), notes("0.51.0-beta")];

  it("finds a build's own notes, with or without its pre-release part", () => {
    assert.equal(notesFor(releases, "0.52.0-beta")?.version, "0.52.0-beta");
    assert.equal(notesFor(releases, "0.52.0")?.version, "0.52.0-beta");
    assert.equal(notesFor(releases, "0.60.0"), null);
    assert.equal(notesFor(releases, "dev"), null);
  });

  it("says what is new once a version: when the notes are not the ones this install saw", () => {
    assert.equal(owesWhatsNew(releases, "0.53.0-beta", "0.52.0-beta"), true);
    assert.equal(owesWhatsNew(releases, "0.53.0-beta", ""), true);
    assert.equal(owesWhatsNew(releases, "0.53.0-beta", "0.53.0-beta"), false);
    assert.equal(owesWhatsNew(releases, "0.53.0", "0.53.0-beta"), false);
    // A build with no notes of its own says nothing.
    assert.equal(owesWhatsNew(releases, "0.60.0", "0.53.0-beta"), false);
    assert.equal(owesWhatsNew(releases, "dev", ""), false);
  });

  it("shows a build its own release and the ones before it, newest first", () => {
    assert.deepEqual(releasesUpTo([...releases].reverse(), "0.52.0-beta").map((r) => r.version), ["0.52.0-beta", "0.51.0-beta"]);
    assert.deepEqual(releasesUpTo(releases, "0.52.0").map((r) => r.version), ["0.52.0-beta", "0.51.0-beta"]);
    assert.deepEqual(releasesUpTo(releases, "dev").map((r) => r.version), ["0.53.0-beta", "0.52.0-beta", "0.51.0-beta"]);
  });

  it("groups a release's entries by tag, in the tags' order, or keeps one tag", () => {
    const parsed = parseReleaseNotes(good);
    assert.deepEqual(entriesBy(parsed).map((g) => [g.tag, g.entries.length]), [
      ["new", 2],
      ["fixed", 1],
      ["admin", 1],
    ]);
    assert.deepEqual(entriesBy(parsed, "fixed").map((g) => g.tag), ["fixed"]);
    assert.deepEqual(entriesBy(parsed, "security"), []);
    assert.equal(releaseDay("2026-12-03"), "3 December 2026");
  });

  it("carries the repository's own notes, every entry under a tag", () => {
    assert.ok(RELEASES.length >= 2);
    for (const r of RELEASES) {
      assert.ok(r.entries.length > 0, r.version);
      for (const e of r.entries) assert.ok((RELEASE_TAGS as readonly string[]).includes(e.tag), `${r.version}: ${e.headline}`);
    }
  });
});

// The check a release's pull request is held to (`pnpm release-notes:check`). Run where the
// repository's notes are: the image is built from this directory alone and has only the
// file generated from them.
describe("the notes check", () => {
  const gui = resolve(dirname(fileURLToPath(import.meta.url)), "../../..");
  const here = existsSync(resolve(gui, "../../docs/releases")) && existsSync(resolve(gui, "scripts/release-notes.ts"));
  const check = (...args: string[]) => spawnSync(process.execPath, ["--import", "tsx", "scripts/release-notes.ts", "--check", ...args], { cwd: gui, encoding: "utf8" });

  it("passes on the repository's notes: each parses, the file generated from them is current, and this version has its own", { skip: !here }, () => {
    const run = check();
    assert.equal(run.status, 0, run.stderr);
    assert.match(run.stdout, /the release notes are what docs\/releases says/);
  });

  it("fails on an entry without a known tag and on a file that does not parse, naming each line", { skip: !here }, () => {
    const dir = mkdtempSync(join(tmpdir(), "release-notes-"));
    try {
      mkdirSync(dir, { recursive: true });
      writeFileSync(join(dir, "0.53.0-beta.md"), good.replace("## Fixed", "## Bugfixes"));
      writeFileSync(join(dir, "0.52.0-beta.md"), "# 0.52.0\n\n- no head\n");
      const run = check("--dir", dir, "--version", "0.53.0-beta");
      assert.equal(run.status, 1, run.stdout);
      assert.match(run.stderr, /0\.53\.0-beta\.md:16: `Bugfixes` is not a tag's heading/);
      assert.match(run.stderr, /0\.52\.0-beta\.md:1: the file opens with `---`/);
      assert.match(run.stderr, /3 finding\(s\)/);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it("fails where the version being released has no notes", { skip: !here }, () => {
    const dir = mkdtempSync(join(tmpdir(), "release-notes-"));
    try {
      writeFileSync(join(dir, "0.53.0-beta.md"), good);
      assert.equal(check("--dir", dir, "--version", "0.53.0-beta").status, 0);
      const run = check("--dir", dir, "--version", "0.54.0-beta");
      assert.equal(run.status, 1, run.stdout);
      assert.match(run.stderr, /docs\/releases\/0\.54\.0-beta\.md is not there/);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});

describe("the inline Markdown of every release so far", () => {
  // Every title, summary, headline and detail of docs/releases/*.md as it stood at 0.60.0-beta,
  // with the pieces the reader made of it then: the reader that walks the text by hand
  // makes the same pieces of each.
  const fixture = resolve(dirname(fileURLToPath(import.meta.url)), "fixtures/release-inline-parts.json");
  const releases = JSON.parse(readFileSync(fixture, "utf8")) as Record<string, Record<string, unknown>>;

  it("is read into the same pieces", () => {
    assert.ok(Object.keys(releases).length >= 10);
    for (const [file, texts] of Object.entries(releases)) {
      for (const [text, parts] of Object.entries(texts)) assert.deepEqual(inlineParts(text), parts, `${file}: ${text}`);
    }
  });
});
