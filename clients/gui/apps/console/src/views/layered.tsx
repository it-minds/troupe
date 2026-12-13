// What a layered page is made of: the tiles that answer a reader's first questions, the tabs
// that keep one kind of information apart from another, the fold that hides a default, an
// absence or a history until asked, the side sheet that shows one object's detail without
// leaving the page, the problems a page puts before its tiles, and the legend that says
// once what every value's tag means. Small and prop-driven, like `access.tsx`: the profile
// page, the toolkit page and the session sheet each hand these what they read, and nothing
// here reads the plane itself.
//
// The first view of a page answers state, the answers, the exceptions and the counts; a
// tab holds one kind of information (what was set, what was derived, what is live, what
// is in effect); a fold holds what a reader asks for seldom; a sheet one thing's detail;
// a tooltip a definition or a raw id; and nothing is shown twice on one page.

import { useEffect, useId, useRef, useState } from "react";
import type { JSX, ReactNode } from "react";
import { PROVENANCE_WORDS, ProvenanceTag } from "./access";
import type { Provenance } from "./access";

/** One of a page's tabs: its id in the address, its word, and where it links. */
export interface Tab<T extends string> {
  id: T;
  label: string;
  href: string;
  /** A count after the word, where the tab is a list: the servers, the agents. */
  count?: number | null;
}

/**
 * A page's tabs, each a link so a reload, a bookmark and the back button keep the tab, the
 * current one marked as the page. The same strip the team page draws.
 */
export function Tabs<T extends string>({ tabs, current, label }: { tabs: Tab<T>[]; current: T; label: string }): JSX.Element {
  return (
    <nav className="tabs" aria-label={label}>
      {tabs.map((t) => (
        <a key={t.id} href={t.href} aria-current={t.id === current ? "page" : undefined}>
          {t.label}
          {t.count !== undefined && t.count !== null && <span className="count"> {t.count}</span>}
        </a>
      ))}
    </nav>
  );
}

/** The tab the address names, or the first where it names none or one the page has not. */
export function tabOf<T extends string>(ids: readonly T[], said: string | undefined): T {
  return (ids as readonly string[]).includes(said ?? "") ? (said as T) : ids[0]!;
}

/** The grid a page's answer tiles sit in, named for a screen reader. */
export function Tiles({ label, children }: { label: string; children: ReactNode }): JSX.Element {
  return (
    <div className="tiles" role="list" aria-label={label}>
      {children}
    </div>
  );
}

/**
 * One answer to a reader's first question: the question as its label, the answer in a
 * line, what qualifies it under that, and where the answer was read from as a tag. A link
 * where a tab or a page holds the whole of it.
 */
export function AnswerTile({
  label,
  answer,
  context,
  source,
  kind,
  href,
  more = "See all",
  tone,
}: {
  label: string;
  answer: ReactNode;
  context?: ReactNode;
  /** The plane's source word for the answer: `set here`, `toolkit v3`, `default`, `live`. */
  source?: string | null;
  /** The source's kind where the word alone does not say it. */
  kind?: Provenance;
  href?: string | null;
  /** The link's words, where `href` is given. */
  more?: string;
  /** `waiting` where the answer wants a person's eye, `denied` where it is a refusal. */
  tone?: "waiting" | "denied";
}): JSX.Element {
  const id = useId();
  return (
    <section className={`tile${tone ? ` ${tone}` : ""}`} role="listitem" aria-labelledby={id}>
      <h3 id={id} className="label">
        {label}
      </h3>
      <div className="answer">{answer}</div>
      {context !== undefined && context !== null && <div className="context">{context}</div>}
      {(source || href) && (
        <div className="foot">
          {source && <ProvenanceTag source={source} {...(kind ? { kind } : {})} />}
          {href && (
            <a className="more" href={href}>
              {more}
            </a>
          )}
        </div>
      )}
    </section>
  );
}

/**
 * What a reader asks for seldom, behind one click: a default, an absence, a history, a raw
 * id. The summary says what is inside and how much, so the fold is skipped without a loss.
 * Drawn as a button rather than a `<details>` so that what it holds is not in the page
 * until asked, and so a test opens it the way a person does.
 */
export function Fold({ summary, open: openAtFirst = false, children }: { summary: ReactNode; open?: boolean; children: ReactNode }): JSX.Element {
  const [open, setOpen] = useState(openAtFirst);
  const id = useId();
  return (
    <div className={`fold${open ? " open" : ""}`}>
      <button type="button" className="fold-summary" aria-expanded={open} aria-controls={id} onClick={() => setOpen((o) => !o)}>
        <span className="glyph" aria-hidden="true">
          {open ? "▾" : "▸"}
        </span>{" "}
        {summary}
      </button>
      {open && (
        <div id={id} className="fold-body">
          {children}
        </div>
      )}
    </div>
  );
}

/**
 * One object's detail beside the page: an agent's prompt, a server's identity. Named by its
 * title for a screen reader, closed by its button, by Escape and by a click outside it, and
 * the page behind it stays where it was.
 */
export function Sheet({ title, onClose, children }: { title: string; onClose: () => void; children: ReactNode }): JSX.Element {
  const close = useRef<HTMLButtonElement>(null);
  const id = useId();
  useEffect(() => {
    close.current?.focus();
    const onKey = (e: KeyboardEvent) => {
      if (e.key === "Escape") onClose();
    };
    globalThis.addEventListener("keydown", onKey);
    return () => globalThis.removeEventListener("keydown", onKey);
  }, [onClose]);
  return (
    <div className="sheet-backdrop" onClick={onClose}>
      <aside className="sheet" role="dialog" aria-modal="true" aria-labelledby={id} onClick={(e) => e.stopPropagation()}>
        <header>
          <h2 id={id}>{title}</h2>
          <button ref={close} type="button" onClick={onClose}>
            Close
          </button>
        </header>
        <div className="sheet-body">{children}</div>
      </aside>
    </div>
  );
}

/** One problem a page puts before its tiles: what is wrong, in the plane's words, and where to fix it. */
export interface Problem {
  text: ReactNode;
  href?: string | null;
  /** The link's words: `Fix`, `See the pods`. */
  fix?: string;
}

/** The problems a page has, counted and each with its way out; nothing where there are none. */
export function Problems({ problems, what = "problem" }: { problems: Problem[]; what?: string }): JSX.Element | null {
  if (problems.length === 0) return null;
  const n = problems.length;
  return (
    <div className="banner problems" role="status">
      <span className="status waiting">
        <span aria-hidden="true">◆</span> {n} {n === 1 ? what : `${what}s`}
      </span>
      <ul className="plain">
        {problems.map((p, i) => (
          <li key={i}>
            <span>{p.text}</span>
            {p.href && (
              <a href={p.href}>
                {p.fix ?? "Fix"}
              </a>
            )}
          </li>
        ))}
      </ul>
    </div>
  );
}

/**
 * Said once at the top of a layered page: what the tag after each value means. The
 * toolkit's tag carries the version the page was read against, where there is one.
 */
export function ProvenanceLegend({ toolkit }: { toolkit?: string | null }): JSX.Element {
  const kinds: Provenance[] = ["here", "toolkit", "default", "live"];
  return (
    <p className="legend hint">
      Every value says where it comes from:{" "}
      {kinds.map((k, i) => (
        <span key={k}>
          {i > 0 && " · "}
          <ProvenanceTag source={k === "toolkit" && toolkit ? toolkit : PROVENANCE_WORDS[k].word} kind={k} />
        </span>
      ))}
    </p>
  );
}
