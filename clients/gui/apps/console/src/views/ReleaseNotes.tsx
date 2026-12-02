// What's new: the notes of the release this console is, and of the ones before it, which it
// carries built in (`RELEASES`, generated from docs/releases/*.md), as the desktop app
// does. A line at the top of the page says so once after the console's version changed;
// it and the version at the foot of the map open the notes: the release's name and day,
// its entries grouped by tag, the tags as chips that keep one, and a picker for the
// releases before.
//
// A tag's chip wears a status's colours, a glyph and a word before them: no colour is
// added for it, and none is the reserved one.

import { useEffect, useMemo, useRef, useState, useSyncExternalStore } from "react";
import type { JSX } from "react";
import { RELEASES, RELEASE_TAGS, RELEASE_TAG_WORDS, entriesBy, inlineParts, notesFor, owesWhatsNew, releaseDay, releasesUpTo } from "@troupe/client";
import type { ReleaseNotes, ReleaseTag } from "@troupe/client";

/** Each tag's chip: the status whose colours it wears, and the glyph that says it without them. */
export const TAG_LOOK: Record<ReleaseTag, { status: string; glyph: string }> = {
  new: { status: "new", glyph: "+" },
  improved: { status: "private", glyph: "↑" },
  changed: { status: "offline", glyph: "⇄" },
  fixed: { status: "allowed", glyph: "✓" },
  security: { status: "denied", glyph: "◆" },
  admin: { status: "queued", glyph: "!" },
};

const SEEN = "troupe.console.whatsnew.seen";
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
function seenVersion(): string {
  if (seen === null) {
    try {
      seen = globalThis.localStorage?.getItem(SEEN) ?? "";
    } catch {
      seen = "";
    }
  }
  return seen;
}

/** The notes this build has of its own release; null for a build that is no release. */
export function ownNotes(): ReleaseNotes | null {
  return notesFor(RELEASES, __TROUPE_VERSION__);
}

/** This browser has seen what the console's version carries: the line is not shown for it again. */
export function markNotesSeen(): void {
  const own = ownNotes();
  if (!own || seenVersion() === own.version) return;
  seen = own.version;
  try {
    globalThis.localStorage?.setItem(SEEN, own.version);
  } catch {
    /* a convenience: without storage it is said again next time */
  }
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

/** For a test: shut, and as a browser that kept nothing. */
export function resetReleaseNotes(): void {
  open = false;
  seen = null;
  changed();
}

function Inline({ text }: { text: string }): JSX.Element {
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

function Notes({ notes }: { notes: ReleaseNotes }): JSX.Element {
  const [only, setOnly] = useState<ReleaseTag | null>(null);
  const counts = useMemo(() => new Map(RELEASE_TAGS.map((tag) => [tag, notes.entries.filter((e) => e.tag === tag).length])), [notes]);
  // A tag kept from another release that this one has nothing under is every tag.
  const kept = only !== null && (counts.get(only) ?? 0) > 0 ? only : null;

  return (
    <>
      <div className="notes-filter" role="group" aria-label="Show">
        <button type="button" className="chip all" aria-pressed={kept === null} onClick={() => setOnly(null)}>
          All <span className="n">{notes.entries.length}</span>
        </button>
        {RELEASE_TAGS.filter((tag) => (counts.get(tag) ?? 0) > 0).map((tag) => (
          <button key={tag} type="button" className={`chip ${TAG_LOOK[tag].status}`} aria-pressed={kept === tag} title={RELEASE_TAG_WORDS[tag].says} onClick={() => setOnly(kept === tag ? null : tag)}>
            <span aria-hidden="true">{TAG_LOOK[tag].glyph}</span>
            {RELEASE_TAG_WORDS[tag].label} <span className="n">{counts.get(tag)}</span>
          </button>
        ))}
      </div>
      {notes.summary && <p className="notes-summary">{notes.summary}</p>}
      {entriesBy(notes, kept).map(({ tag, entries }) => (
        <section key={tag} className="notes-group" aria-label={RELEASE_TAG_WORDS[tag].label}>
          <h3>
            <span className={`chip ${TAG_LOOK[tag].status}`} title={RELEASE_TAG_WORDS[tag].says}>
              <span aria-hidden="true">{TAG_LOOK[tag].glyph}</span>
              {RELEASE_TAG_WORDS[tag].label}
            </span>
          </h3>
          <ul>
            {entries.map((entry, i) => (
              <li key={i}>
                <h4>
                  <Inline text={entry.headline} />
                </h4>
                {entry.detail && (
                  <p>
                    <Inline text={entry.detail} />
                  </p>
                )}
                {entry.refs.length > 0 && <span className="refs">{entry.refs.map((n) => `#${n}`).join(" · ")}</span>}
              </li>
            ))}
          </ul>
        </section>
      ))}
    </>
  );
}

function Modal({ onClose }: { onClose: () => void }): JSX.Element | null {
  const releases = useMemo(() => releasesUpTo(RELEASES, __TROUPE_VERSION__), []);
  const [version, setVersion] = useState<string>(() => ownNotes()?.version ?? releases[0]?.version ?? "");
  const box = useRef<HTMLDivElement>(null);
  const close = useRef<HTMLButtonElement>(null);
  // Escape shuts it, Tab stays inside it, and the focus goes back to what opened it.
  useEffect(() => {
    const opener = document.activeElement instanceof HTMLElement ? document.activeElement : null;
    close.current?.focus();
    const keys = (e: KeyboardEvent): void => {
      if (e.key === "Escape") onClose();
      if (e.key !== "Tab" || !box.current) return;
      const stops = [...box.current.querySelectorAll<HTMLElement>("button, select, a[href], [tabindex]")].filter((el) => el.tabIndex >= 0);
      const first = stops[0];
      const last = stops[stops.length - 1];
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
  }, [onClose]);
  const notes = releases.find((r) => r.version === version) ?? releases[0];
  if (!notes) return null;

  return (
    <div className="notes-scrim" onClick={onClose}>
      <div ref={box} className="release-notes" role="dialog" aria-modal="true" aria-labelledby="release-notes-title" onClick={(e) => e.stopPropagation()}>
        <header className="notes-head">
          <div className="lead">
            <span className="screen">What's new</span>
            <h2 id="release-notes-title">Troupe {notes.version}</h2>
            <p className="notes-title">{notes.title}</p>
            <span className="day">{releaseDay(notes.date)}</span>
          </div>
          <div className="side">
            <button ref={close} type="button" onClick={onClose}>
              Close
            </button>
            {releases.length > 1 && (
              <label>
                <span>Release</span>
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

/** The console's version, at the foot of the map: it opens the notes where this build has its release's. */
export function VersionLine(): JSX.Element {
  if (!ownNotes()) return <span className="mono version">console {__TROUPE_VERSION__}</span>;
  return (
    <button type="button" className="mono version" title="What's new in this version" onClick={openReleaseNotes}>
      console {__TROUPE_VERSION__}
    </button>
  );
}

/** "What's new", said once after the console's version changed, and the notes it opens. */
export function WhatsNew(): JSX.Element | null {
  const isOpen = useSyncExternalStore(subscribe, () => open);
  const last = useSyncExternalStore(subscribe, seenVersion);
  const notes = ownNotes();
  const owed = owesWhatsNew(RELEASES, __TROUPE_VERSION__, last);
  if (!notes) return null;
  return (
    <>
      {owed && !isOpen && (
        <section className="banner whats-new" aria-label="What's new">
          <p>
            <span className="screen">What's new</span>
            <strong>Troupe {notes.version}</strong> {notes.title}
          </p>
          <div className="actions">
            <button type="button" onClick={openReleaseNotes}>
              Read the notes
            </button>
            <button type="button" onClick={markNotesSeen}>
              Dismiss
            </button>
          </div>
        </section>
      )}
      {isOpen && <Modal onClose={closeReleaseNotes} />}
    </>
  );
}
