// Where things are on a page jsdom does not lay out. A transcript that draws only the turns
// near the reader (the desktop's, troupe #1192) needs a screen and a scroll position to know
// which those are, and a test that reads the whole of it scrolls through it, as a person
// would, rather than finding everything drawn at once.

import { sleep } from "./page";

export interface LaidOut {
  /** Scroll to `y` from the top (kept within what there is to scroll) and say so, as a browser does. */
  scrollTo(y: number): Promise<void>;
  /** Scroll by `dy`. */
  scrollBy(dy: number): Promise<void>;
  /** How high the screen is. */
  readonly height: number;
  /** How high everything in it is. */
  contentHeight(): number;
  /** Put jsdom's own (empty) layout back. */
  undo(): void;
}

/**
 * Lay `container` out: a screen `height` high that scrolls, its children stacked top to
 * bottom with nothing between them, each `heightOf(child)` high or, with an inline height,
 * that. A child matching `through` is looked through: its own children stack in its place
 * (a `display: contents` turn, and the box the newest turn is drawn in, whose own height
 * is what is in it). Anything deeper is where the child holding it is.
 */
export function layOut(container: HTMLElement, opts: { height?: number; heightOf?: (el: Element) => number; through?: string } = {}): LaidOut {
  const height = opts.height ?? 600;
  const heightOf = opts.heightOf ?? (() => 100);
  const through = opts.through ?? ".turn-group, .live-tail";
  const original = Element.prototype.getBoundingClientRect;
  const rect = (top: number, h: number): DOMRect =>
    ({ top, bottom: top + h, height: h, y: top, left: 0, right: 800, width: 800, x: 0, toJSON: () => ({}) }) as DOMRect;
  const flat = (el: Element): Element[] => [...el.children].flatMap((c) => (c.matches(through) ? flat(c) : [c]));
  const items = (): Element[] => flat(container);
  // Whether `el` is the container, or stands in it only through elements with no box.
  const open = (el: Element | null): boolean => el === container || (el !== null && el.matches(through) && open(el.parentElement));
  const tall = (el: Element): number => {
    const inline = (el as HTMLElement).style?.height;
    return inline ? parseFloat(inline) : heightOf(el);
  };
  const contentHeight = (): number => items().reduce((sum, el) => sum + tall(el), 0);

  Element.prototype.getBoundingClientRect = function (this: Element): DOMRect {
    if (this === container) return rect(0, height);
    if (!container.contains(this)) return original.call(this);
    if (open(this)) return rect(0, 0);
    let item: Element = this;
    while (item.parentElement && !open(item.parentElement)) item = item.parentElement;
    let y = -container.scrollTop;
    for (const el of items()) {
      if (el === item) return rect(y, tall(el));
      y += tall(el);
    }
    return rect(0, 0);
  };

  const scrollTo = async (y: number): Promise<void> => {
    container.scrollTop = Math.max(0, Math.min(y, contentHeight() - height));
    container.dispatchEvent(new Event("scroll"));
    // What the scroll draws is a render away, and what that draws may ask for one more.
    await sleep(30);
    await sleep(30);
  };
  return {
    scrollTo,
    scrollBy: (dy) => scrollTo(container.scrollTop + dy),
    height,
    contentHeight,
    undo: () => {
      Element.prototype.getBoundingClientRect = original;
    },
  };
}

/**
 * Everything `read` finds in a laid-out container from its top to its bottom, in order and
 * once each: it is scrolled a screen at a time, each screen read as it is drawn.
 */
export async function readThrough(laid: LaidOut, container: HTMLElement, read: () => string[]): Promise<string[]> {
  const seen: string[] = [];
  const take = (): void => {
    for (const t of read()) if (!seen.includes(t)) seen.push(t);
  };
  await laid.scrollTo(0);
  take();
  for (let guard = 0; guard < 10_000; guard++) {
    const at = container.scrollTop;
    await laid.scrollBy(laid.height / 2);
    take();
    if (container.scrollTop === at) break;
  }
  return seen;
}
