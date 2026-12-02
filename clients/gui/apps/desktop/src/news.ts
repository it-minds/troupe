// Platform news in the app: what the plane says shows to this person now, kept here
// between its answers and held to the clock, since the plane sends nothing when a
// message's time comes or passes (`@troupe/client`'s news). The plane's watch hands a
// change on (`noticeNews`, from hooks.ts); the hook asks at each sign-in, and again when
// the next message is due. A plane without news is asked nothing.
//
// "Later" is this window's: a message put off is not shown again until the app starts
// again, and nothing is told to the plane. Dismissing is the plane's, so it holds on the
// person's other machines.

import { useCallback, useEffect, useSyncExternalStore } from "react";
import { dismissNews, newsFrom, nextNewsChange, planeKnowsNews, planeNews, showingNews } from "@troupe/client";
import type { AuthSession, NewsItem, NewsNow } from "@troupe/client";

interface Kept {
  /** What the plane last said; null while there is no plane to say it. */
  now: NewsNow | null;
  /** The messages put off in this window. */
  later: ReadonlySet<string>;
}

let kept: Kept = { now: null, later: new Set() };
const listeners = new Set<() => void>();

function keep(next: Partial<Kept>): void {
  kept = { ...kept, ...next };
  for (const listener of listeners) listener();
}

function subscribe(listener: () => void): () => void {
  listeners.add(listener);
  return () => listeners.delete(listener);
}

/** What the plane says shows to the person: its answer, or a change told on their watch. */
export function noticeNews(answer: unknown): void {
  keep({ now: newsFrom(answer) });
}

/** For a test: nothing kept, nothing put off. */
export function forgetNews(): void {
  keep({ now: null, later: new Set() });
}

// A browser's timer holds about 24 days; a message due later than this is asked for again on the way.
const LONGEST_WAIT = 6 * 3_600_000;

export interface PlaneNews {
  /** The messages to show, the important ones first: not those whose end has come, nor those put off. */
  items: NewsItem[];
  /** Put a message away on the plane; rejects, and leaves it, where the plane refuses. */
  dismiss: (id: string) => Promise<void>;
  /** Put a message off until the app starts again. */
  later: (id: string) => void;
}

/**
 * The app's half of platform news: asked at each sign-in from a plane that keeps it,
 * dropped at sign-out, and asked again when the next message begins or one ends.
 */
export function usePlaneNews(auth: AuthSession | null): PlaneNews {
  const state = useSyncExternalStore(subscribe, () => kept);

  useEffect(() => {
    let live = true;
    keep({ now: null });
    if (auth) {
      void planeKnowsNews(auth)
        .then((known) => (known ? planeNews(auth) : null))
        .then((now) => {
          if (live && now) keep({ now });
        })
        .catch(() => undefined);
    }
    return () => {
      live = false;
    };
  }, [auth]);

  // Nothing is sent when a time passes, so the next one is waited for here.
  const due = state.now ? nextNewsChange(state.now) : null;
  useEffect(() => {
    if (!auth || due === null) return;
    const timer = setTimeout(
      () => {
        void planeNews(auth)
          .then((now) => keep({ now }))
          // Unanswered, what is kept is drawn again against the clock, so an ended message still goes.
          .catch(() => keep({}));
      },
      Math.min(Math.max(due - Date.now(), 0) + 250, LONGEST_WAIT),
    );
    return () => clearTimeout(timer);
  }, [auth, due, state]);

  const dismiss = useCallback(
    async (id: string): Promise<void> => {
      if (!auth) return;
      keep({ now: await dismissNews(auth, id) });
    },
    [auth],
  );
  const later = useCallback((id: string): void => keep({ later: new Set([...kept.later, id]) }), []);

  const items = state.now ? showingNews(state.now).filter((n) => !state.later.has(n.id)) : [];
  return { items, dismiss, later };
}
