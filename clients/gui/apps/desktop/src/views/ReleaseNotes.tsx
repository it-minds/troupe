// What's new: the notes of the release this build is, and of the ones before it, which the
// app carries built in (`RELEASES`, generated from docs/releases/*.md). A modal with the
// release's name and day, its entries grouped by tag, each tag a chip, the chips at the top
// to keep one tag, and a picker for the releases before. It opens from the nudge that says
// so once after an update (views/Notices) and from the version in the launcher's footer.
//
// A tag's chip is a status pill of the design (docs/design/DESIGN.md), a glyph and a word
// before a colour: no colour is added for it, and none is the reserved one.

import { useEffect, useMemo, useRef, useState, useSyncExternalStore } from "react";
import type { JSX, RefObject } from "react";
import { RELEASES, RELEASE_TAGS, RELEASE_TAG_WORDS, entriesBy, inlineParts, notesFor, owesWhatsNew, releaseDay, releasesUpTo } from "@troupe/client";
import type { ReleaseNotes, ReleaseTag } from "@troupe/client";
import { prefs } from "../shell";

/** Each tag's pill: the status whose colours it wears, and the glyph that says it without them. */
export const TAG_LOOK: Record<ReleaseTag, { pill: string; glyph: string }> = {
  new: { pill: "new", glyph: "+" },
  improved: { pill: "private", glyph: "↑" },
  changed: { pill: "offline", glyph: "⇄" },
  fixed: { pill: "allowed", glyph: "✓" },
  security: { pill: "denied", glyph: "◆" },
  admin: { pill: "queued", glyph: "!" },
};

// -- whether it is open, and what this install has seen ---------------------------------

const SEEN = "whatsnew.seen";
let open = false;
let seen: string | null = null;
const listeners = new Set<() => void>();
const changed = (): void => {
  for (const listener of listeners) listener();
};
const subscribe = (listener: () => void): (() => void) => {
  listeners.add(listener);
  return () => listeners.delete(listener);
};
const seenVersion = (): string => (seen ??= prefs.get(SEEN));

/** The notes this build has of its own release; null for a build that is no release. */
export function ownNotes(): ReleaseNotes | null {
  return notesFor(RELEASES, __TROUPE_VERSION__);
}

/** This install has seen what its version carries: the nudge is not shown for it again. */
export function markNotesSeen(): void {
  const own = ownNotes();
  if (!own || seenVersion() === own.version) return;
  seen = own.version;
  prefs.set(SEEN, own.version);
  changed();
}

/** Open the notes, which is also reading them. */
export function openReleaseNotes(): void {
  open = true;
  markNotesSeen();
  changed();
}

export function closeReleaseNotes(): void {
  open = false;
  changed();
}

/** For a test: shut, and as an install that has seen `version` (none by default). */
export function resetReleaseNotes(version = ""): void {
  open = false;
  seen = version;
  prefs.set(SEEN, version);
  changed();
}

/** Whether the notes are open, and whether this install is still owed the nudge. */
export function useReleaseNotes(): { open: boolean; owed: boolean } {
  const isOpen = useSyncExternalStore(subscribe, () => open);
  const last = useSyncExternalStore(subscribe, seenVersion);
  return { open: isOpen, owed: owesWhatsNew(RELEASES, __TROUPE_VERSION__, last) };
}

// -- a modal's keys ---------------------------------------------------------------------

/**
 * A modal's keys: Escape shuts it and Tab stays inside it. The focus goes into it when it
 * opens, unless the person is typing somewhere (`quiet`: something that arrived by itself
 * never takes the focus from a field), and back to what had it when the modal shuts.
 */
export function useModalKeys(box: RefObject<HTMLElement | null>, onClose: () => void, quiet = false): void {
  useEffect(() => {
    const opener = document.activeElement instanceof HTMLElement ? document.activeElement : null;
    const typing = opener !== null && (opener.matches("input, textarea, select") || opener.isContentEditable);
    const stops = (): HTMLElement[] =>
      box.current ? [...box.current.querySelectorAll<HTMLElement>("button, select, input, textarea, a[href], [tabindex]")].filter((el) => !(el as HTMLButtonElement).disabled && el.tabIndex >= 0) : [];
    if (!(quiet && typing)) (box.current?.querySelector<HTMLElement>("[data-autofocus]") ?? stops()[0])?.focus();
    const keys = (e: KeyboardEvent): void => {
      if (e.key === "Escape") {
        e.stopPropagation();
        onClose();
      }
      if (e.key !== "Tab" || !box.current) return;
      // Typing behind it goes on until the person turns to it; then Tab stays inside.
      if (quiet && typing && document.activeElement === opener) return;
      const all = stops();
      const first = all[0];
      const last = all[all.length - 1];
      if (!first || !last) return;
      const inside = box.current.contains(document.activeElement);
      if (e.shiftKey && (document.activeElement === first || !inside)) {
        e.preventDefault();
        last.focus();
      } else if (!e.shiftKey && (document.activeElement === last || !inside)) {
        e.preventDefault();
        first.focus();
      }
    };
    document.addEventListener("keydown", keys);
    return () => {
      document.removeEventListener("keydown", keys);
      opener?.focus();
    };
  }, [box, onClose, quiet]);
}

// -- the notes --------------------------------------------------------------------------

/** An entry's words: bold, code and links drawn, everything else as written. */
export function Inline({ text }: { text: string }): JSX.Element {
  return (
    <>
      {inlineParts(text).map((part, i) =>
        part.kind === "strong" ? (
          <strong key={i}>{part.text}</strong>
        ) : part.kind === "em" ? (
          <em key={i}>{part.text}</em>
        ) : part.kind === "code" ? (
          <code key={i}>{part.text}</code>
        ) : part.kind === "link" ? (
          <a key={i} href={part.href} target="_blank" rel="noreferrer noopener">
            {part.text}
          </a>
        ) : (
          part.text
        ),
      )}
    </>
  );
}

/** A tag as a chip: its glyph, its word, its status's colours. */
export function TagChip({ tag }: { tag: ReleaseTag }): JSX.Element {
  return (
    <span className={`pill ${TAG_LOOK[tag].pill}`} title={RELEASE_TAG_WORDS[tag].says}>
      <span aria-hidden="true">{TAG_LOOK[tag].glyph}</span>
      {RELEASE_TAG_WORDS[tag].label}
    </span>
  );
}

/** One release's notes: the filter, what the release is about, then its entries by tag. */
export function Notes({ notes }: { notes: ReleaseNotes }): JSX.Element {
  const [only, setOnly] = useState<ReleaseTag | null>(null);
  const counts = useMemo(() => new Map(RELEASE_TAGS.map((tag) => [tag, notes.entries.filter((e) => e.tag === tag).length])), [notes]);
  // A tag kept from another release that this one has nothing under is every tag.
  const kept = only !== null && (counts.get(only) ?? 0) > 0 ? only : null;
  const groups = entriesBy(notes, kept);

  return (
    <>
      <div className="notes-filter" role="group" aria-label="Show">
        <button type="button" className="pill all" aria-pressed={kept === null} onClick={() => setOnly(null)}>
          All <span className="n">{notes.entries.length}</span>
        </button>
        {RELEASE_TAGS.filter((tag) => (counts.get(tag) ?? 0) > 0).map((tag) => (
          <button key={tag} type="button" className={`pill ${TAG_LOOK[tag].pill}`} aria-pressed={kept === tag} title={RELEASE_TAG_WORDS[tag].says} onClick={() => setOnly(kept === tag ? null : tag)}>
            <span aria-hidden="true">{TAG_LOOK[tag].glyph}</span>
            {RELEASE_TAG_WORDS[tag].label} <span className="n">{counts.get(tag)}</span>
          </button>
        ))}
      </div>
      {notes.summary && <p className="notes-summary">{notes.summary}</p>}
      {groups.map(({ tag, entries }) => (
        <section key={tag} className="notes-group" aria-label={RELEASE_TAG_WORDS[tag].label}>
          <h2>
            <TagChip tag={tag} />
          </h2>
          <ul>
            {entries.map((entry, i) => (
              <li key={i}>
                <h3>
                  <Inline text={entry.headline} />
                </h3>
                {entry.detail && (
                  <p>
                    <Inline text={entry.detail} />
                  </p>
                )}
                {entry.refs.length > 0 && <span className="micro refs">{entry.refs.map((n) => `#${n}`).join(" · ")}</span>}
              </li>
            ))}
          </ul>
        </section>
      ))}
    </>
  );
}

/** The notes' modal: this build's release first, the ones before it behind the picker. */
export function ReleaseNotesModal({ onClose }: { onClose: () => void }): JSX.Element | null {
  const releases = useMemo(() => releasesUpTo(RELEASES, __TROUPE_VERSION__), []);
  const [version, setVersion] = useState<string>(() => ownNotes()?.version ?? releases[0]?.version ?? "");
  const box = useRef<HTMLDivElement>(null);
  useModalKeys(box, onClose);
  const notes = releases.find((r) => r.version === version) ?? releases[0];
  if (!notes) return null;

  return (
    <div className="scrim" onClick={onClose}>
      <div ref={box} className="dialog wide release-notes" role="dialog" aria-modal="true" aria-labelledby="release-notes-title" onClick={(e) => e.stopPropagation()}>
        <header className="notes-head">
          <div className="lead">
            <span className="screen">What's new</span>
            <h1 id="release-notes-title">Troupe {notes.version}</h1>
            <p className="notes-title">{notes.title}</p>
            <span className="micro">{releaseDay(notes.date)}</span>
          </div>
          <div className="side">
            <button type="button" className="link" data-autofocus onClick={onClose}>
              Close
            </button>
            {releases.length > 1 && (
              <label>
                Release
                <select value={notes.version} onChange={(e) => setVersion(e.target.value)}>
                  {releases.map((r) => (
                    <option key={r.version} value={r.version}>
                      {r.version} · {releaseDay(r.date)}
                    </option>
                  ))}
                </select>
              </label>
            )}
          </div>
        </header>
        <div className="notes-body" tabIndex={0}>
          <Notes notes={notes} />
        </div>
      </div>
    </div>
  );
}
