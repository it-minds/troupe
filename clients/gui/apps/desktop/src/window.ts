// Drawing only the turns near the reader (troupe #1192). A session that never compacted, or
// one paged all the way back, holds a thousand turns and more; drawn at once that was some
// 21,000 elements and a long first render. The transcript draws the turns within a screen
// of what is on it, a few more either side, and keeps the room of the rest above and below
// as two empty blocks, so the scrollbar is the whole session's and a drag lands where it
// points. A turn's height is what it measured when it was last drawn, or the first drawn
// turns' average until it has been; the reader's place is held whenever the drawn turns
// change (`holdPlace`), so a guess that was wrong moves nothing on screen.

import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import type { RefObject } from "react";
import { holdPlace } from "./anchor";

/** The turns drawn before anything is laid out, from the last: where a session opens. */
export const TAIL = 30;
/** Turns drawn past the ones a screen either side reaches, so a short scroll draws nothing new. */
const PAD = 5;
/** What a turn not yet drawn is reckoned at before any turn has been measured, in pixels. */
const GUESS = 240;

/** Which turns are drawn: from `first` through `last`, by key; `last` null is through the newest, which a new turn joins. */
interface Span {
  first: string | null;
  last: string | null;
}

export interface TurnWindow {
  /** The first turn drawn, by index. */
  start: number;
  /** One past the last turn drawn. */
  end: number;
  /** The room the turns before `start` take, in pixels (0: none, no block drawn). */
  above: number;
  /** The room the turns from `end` take. */
  below: number;
  /** Whether the newest turn is drawn. */
  atTail: boolean;
  /** Draw the newest turns again, for what the session adds: `then` runs once they are. */
  toTail: (then: () => void) => void;
}

/** Where `el`'s children are on screen, top to bottom: a turn has no box of its own. */
function spanOf(el: Element): { top: number; bottom: number } | null {
  const first = el.firstElementChild;
  const last = el.lastElementChild;
  if (!first || !last) return null;
  return { top: first.getBoundingClientRect().top, bottom: last.getBoundingClientRect().bottom };
}

/**
 * The turns that meet `[lo, hi]`, given where each starts and how high it is (both in the
 * same frame as `lo` and `hi`): the first and the last, or null for none.
 */
export function meeting(tops: number[], heights: number[], lo: number, hi: number): [number, number] | null {
  let from = -1;
  let to = -1;
  for (let i = 0; i < tops.length; i++) {
    if (tops[i]! + heights[i]! > lo && tops[i]! < hi) {
      if (from < 0) from = i;
      to = i;
    }
  }
  return from < 0 ? null : [from, to];
}

/**
 * The window over a transcript's turns (`keys`, oldest first) drawn into `stream`, the
 * element that scrolls. Its turns are `.turn-group` children carrying `data-turn` (the
 * newest inside a `.live-tail` child), and the room for the rest is a `.window-gap` before
 * and after them.
 */
export function useTurnWindow(keys: string[], stream: RefObject<HTMLElement | null>): TurnWindow {
  const [span, setSpan] = useState<Span>({ first: null, last: null });
  const heights = useRef(new Map<string, number>());
  const guess = useRef<number | null>(null);
  const rowGap = useRef(0);

  const n = keys.length;
  const index = useMemo(() => new Map(keys.map((k, i) => [k, i])), [keys]);
  let end = span.last === null ? n : (index.get(span.last) ?? n - 1) + 1;
  let start = span.first === null ? Math.max(0, end - TAIL) : (index.get(span.first) ?? Math.max(0, end - TAIL));
  if (start >= end) start = Math.max(0, end - TAIL);
  // Following the newest, the oldest drawn give way as new turns come, so the count stays bounded.
  if (span.last === null && end - start > 2 * TAIL) start = end - TAIL;
  end = Math.max(end, start);

  const est = (k: string): number => heights.current.get(k) ?? guess.current ?? GUESS;
  const room = (from: number, to: number): number => {
    let sum = 0;
    for (let i = from; i < to; i++) sum += est(keys[i]!);
    // The block stands for the turns and the gaps after each; the stream adds one after it.
    return sum === 0 ? 0 : Math.max(1, sum - rowGap.current);
  };
  const above = room(0, start);
  const below = room(end, n);

  // What the last check saw, for the next: read through refs, so the listeners stay put.
  const now = useRef({ keys, start, end });
  now.current = { keys, start, end };
  const place = useRef<(() => void) | null>(null);
  const tail = useRef<(() => void) | null>(null);

  const check = useCallback((): void => {
    const box = stream.current;
    if (!box || tail.current) return;
    const view = box.getBoundingClientRect();
    // Nothing laid out (hidden, or no layout at all): there is no screen to draw turns near.
    if (view.height <= 0) return;
    const { keys, start, end } = now.current;
    const n = keys.length;
    if (n === 0) return;

    rowGap.current = parseFloat(getComputedStyle(box).rowGap) || 0;
    const drawn = new Map<string, { top: number; bottom: number }>();
    let gapAbove: DOMRect | null = null;
    let gapBelow: DOMRect | null = null;
    // The newest turn is in the part that says what arrives (`.live-tail`), after the rest.
    const children = [...box.children].flatMap((c) => (c.matches(".live-tail") ? [...c.children] : [c]));
    for (const child of children) {
      if (child.matches(".window-gap.above")) gapAbove = child.getBoundingClientRect();
      else if (child.matches(".window-gap.below")) gapBelow = child.getBoundingClientRect();
      else if (child.matches(".turn-group")) {
        const key = (child as HTMLElement).dataset["turn"];
        if (key === undefined) continue;
        const at = spanOf(child);
        heights.current.set(key, at ? at.bottom - at.top + rowGap.current : 0);
        if (at) drawn.set(key, at);
      }
    }
    if (guess.current === null && drawn.size > 0) {
      const measured = [...drawn.keys()].map((k) => heights.current.get(k)!);
      guess.current = measured.reduce((a, b) => a + b, 0) / measured.length || GUESS;
    }

    // Where each turn is on screen: the drawn ones where they are, the rest reckoned from
    // the block that keeps their room.
    const tops: number[] = new Array<number>(n);
    const tall: number[] = new Array<number>(n);
    const firstDrawn = drawn.get(keys[start]!)?.top;
    let y = gapAbove ? gapAbove.top : (firstDrawn ?? view.top);
    for (let i = 0; i < n; i++) {
      const key = keys[i]!;
      if (i === end && gapBelow) y = gapBelow.top;
      const at = i >= start && i < end ? drawn.get(key) : undefined;
      if (at) y = at.top;
      tops[i] = y;
      tall[i] = est(key);
      y += tall[i]!;
    }

    const reach = view.height;
    const met = meeting(tops, tall, view.top - reach, view.bottom + reach);
    if (!met) return;
    const [d0, d1] = met;
    const short = d0 < start || d1 + 1 > end;
    const over = d0 - start > 3 * PAD || end - (d1 + 1) > 3 * PAD;
    if (!short && !over) return;
    const s = Math.max(0, d0 - PAD);
    const e = Math.min(n, d1 + 1 + PAD);
    place.current = holdPlace(box);
    setSpan({ first: keys[s]!, last: e === n ? null : keys[e - 1]! });
  }, [stream]);

  // After the drawn turns changed: the reader's place where it was, then whether the screen
  // now reaches past them (a tall window, or short turns), once the browser has laid it out.
  useLayoutEffect(() => {
    place.current?.();
    place.current = null;
    if (tail.current && span.last === null) {
      const then = tail.current;
      tail.current = null;
      then();
    }
    if (typeof requestAnimationFrame !== "function") return;
    const frame = requestAnimationFrame(check);
    return () => cancelAnimationFrame(frame);
  }, [start, end, n, span, check]);

  useEffect(() => {
    const box = stream.current;
    if (!box) return;
    box.addEventListener("scroll", check, { passive: true });
    const resized = typeof ResizeObserver === "function" ? new ResizeObserver(check) : null;
    resized?.observe(box);
    return () => {
      box.removeEventListener("scroll", check);
      resized?.disconnect();
    };
  }, [stream, check]);

  const atTail = end === n;
  const toTail = useCallback(
    (then: () => void): void => {
      if (atTail) return then();
      tail.current = then;
      setSpan({ first: null, last: null });
    },
    [atTail],
  );

  return { start, end, above, below, atTail, toTail };
}
