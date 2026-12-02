// What the app says over whatever screen is up, at the window's lower corner: platform
// news from the organisation, one message at a time, and "What's new" once after an update.
// One family: a ruled card on the hard shadow, a screen label saying what it is, its words,
// and its way out.
//
// A message is a card the person may leave open while they work. One marked important is
// the same card in a dialog over the app, so it is answered before anything else; it is
// news all the same, not an approval, so it never wears the reserved colour. Dismiss puts a
// message away on the plane, for every machine of the person's; Later, and Escape on the
// dialog, puts it off until the app starts again.

import { useRef, useState } from "react";
import type { JSX } from "react";
import type { AuthSession, NewsItem } from "@troupe/client";
import { usePlaneNews } from "../news";
import { Markdown } from "./Frames";
import { ReleaseNotesModal, closeReleaseNotes, markNotesSeen, openReleaseNotes, ownNotes, useModalKeys, useReleaseNotes } from "./ReleaseNotes";

/** A message's day, as its foot says it: 2 December. */
function day(iso: string): string {
  const at = new Date(iso);
  return Number.isNaN(at.getTime()) ? "" : at.toLocaleDateString("en-GB", { day: "numeric", month: "long" });
}

function NewsCard({
  item,
  place,
  count,
  onDismiss,
  onLater,
}: {
  item: NewsItem;
  /** Which of the messages waiting this is, from 1. */
  place: number;
  count: number;
  onDismiss: () => Promise<void>;
  onLater: () => void;
}): JSX.Element {
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const important = item.tone === "important";
  const foot = [item.by ? `From ${item.by}` : null, day(item.show_from)].filter(Boolean).join(" · ");
  const dismiss = (): void => {
    setBusy(true);
    setError(null);
    onDismiss()
      .catch(() => setError("It was not put away: the platform did not answer. Try again, or leave it for later."))
      .finally(() => setBusy(false));
  };

  return (
    <>
      <div className="notice-head">
        <span className="screen">{important ? "Important news" : "News"}</span>
        {count > 1 && (
          <span className="count" aria-label={`Message ${place} of ${count}`}>
            {place} of {count}
          </span>
        )}
      </div>
      <h2 id={`news-${item.id}`}>{item.title}</h2>
      {item.body && (
        <div className="notice-body">
          <Markdown text={item.body} full />
        </div>
      )}
      {error && (
        <p className="notice-error" role="alert">
          {error}
        </p>
      )}
      <div className="notice-foot">
        {foot && <span className="micro">{foot}</span>}
        <div className="actions">
          <button type="button" onClick={onLater} disabled={busy}>
            Later
          </button>
          <button type="button" className={important ? "primary" : undefined} data-autofocus onClick={dismiss} disabled={busy}>
            Dismiss
          </button>
        </div>
      </div>
    </>
  );
}

/** An important message: the card, in a dialog over the app. */
function ImportantNews({ item, children, onLater }: { item: NewsItem; children: JSX.Element; onLater: () => void }): JSX.Element {
  const box = useRef<HTMLDivElement>(null);
  // It arrived by itself, so it does not take the focus from somebody typing.
  useModalKeys(box, onLater, true);
  return (
    <div className="scrim">
      <div ref={box} className="dialog notice important" role="dialog" aria-modal="true" aria-labelledby={`news-${item.id}`}>
        {children}
      </div>
    </div>
  );
}

/** "What's new in 0.53.0", said once after the app's version changed. */
function WhatsNew(): JSX.Element | null {
  const notes = ownNotes();
  if (!notes) return null;
  return (
    <section className="notice whats-new" aria-label="What's new">
      <div className="notice-head">
        <span className="screen">What's new</span>
      </div>
      <h2>What's new in {notes.version}</h2>
      <p className="notice-line">{notes.title}</p>
      <div className="notice-foot">
        <div className="actions">
          <button type="button" onClick={markNotesSeen}>
            Dismiss
          </button>
          <button type="button" onClick={openReleaseNotes}>
            Read the notes
          </button>
        </div>
      </div>
    </section>
  );
}

/**
 * The corner's cards, and the dialogs they open. The news is the plane's and is asked of
 * one that keeps it; the release notes are the build's own and need nobody signed in.
 */
export function Notices({ auth }: { auth: AuthSession | null }): JSX.Element | null {
  const news = usePlaneNews(auth);
  const notes = useReleaseNotes();
  const item = news.items[0];
  // The place counts the ones answered while these were up, so "2 of 3" follows "1 of 3".
  const [answered, setAnswered] = useState(0);
  const total = answered + news.items.length;
  const next = (): void => setAnswered((n) => (news.items.length > 1 ? n + 1 : 0));
  const later = (): void => {
    if (!item) return;
    news.later(item.id);
    next();
  };
  const card = item ? (
    <NewsCard
      key={item.id}
      item={item}
      place={answered + 1}
      count={total}
      onDismiss={async () => {
        await news.dismiss(item.id);
        next();
      }}
      onLater={later}
    />
  ) : null;
  const important = item?.tone === "important";

  if (!card && !notes.owed && !notes.open) return null;
  return (
    <>
      {(notes.owed || (card && !important)) && !notes.open && (
        <div className="notices">
          {notes.owed && <WhatsNew />}
          {item && card && !important && (
            <section className="notice" aria-labelledby={`news-${item.id}`} aria-live="polite">
              {card}
            </section>
          )}
        </div>
      )}
      {item && card && important && !notes.open && (
        <ImportantNews key={item.id} item={item} onLater={later}>
          {card}
        </ImportantNews>
      )}
      {notes.open && <ReleaseNotesModal onClose={closeReleaseNotes} />}
    </>
  );
}
