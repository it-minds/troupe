// A long transcript draws only the turns near the reader (troupe #1192): a session of a
// thousand turns that never compacted opens with its last few drawn, not all of them;
// scrolling draws the ones reached, a drag far up included; a line that arrives while the
// reader is far up draws the newest turns again and goes to them; and a page Earlier brings
// in goes in above without moving what is on screen, drawn as the reader scrolls to it.
// jsdom lays nothing out, so a screen is laid out for it (`layOut`).

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { WebSocket as NodeWebSocket } from "ws";
import { App } from "../src/App";
import { TAIL } from "../src/window";
import { FakeDaemon } from "../../../packages/client/test/support/daemon.js";
import { longSession } from "../../../packages/client/test/support/long.js";
import { layOut, render, says, startOnTheList, waitFor } from "./support";
import type { LaidOut } from "./support";

const scrolled: Element[] = [];
Element.prototype.scrollIntoView = function scrollIntoView(this: Element) {
  scrolled.push(this);
};
globalThis.WebSocket = NodeWebSocket as unknown as typeof WebSocket;

let daemon: FakeDaemon;
let unmount: (() => void) | null = null;
let laid: LaidOut | null = null;

beforeEach(async () => {
  localStorage.clear();
  localStorage.setItem("troupe.pref.localOnly", "yes");
  startOnTheList();
  scrolled.length = 0;
  daemon = new FakeDaemon({ osUser: "ada" });
  await daemon.start();
  location.hash = `#daemon=${daemon.port}:${daemon.token}`;
});

afterEach(async () => {
  laid?.undo();
  laid = null;
  unmount?.();
  unmount = null;
  location.hash = "";
  await daemon.stop();
});

const stream = (): HTMLElement => document.querySelector<HTMLElement>(".stream")!;
const turns = (): number => stream().querySelectorAll(".turn-group").length;
const people = (): string[] => [...stream().querySelectorAll(".turn.person .body")].map((b) => b.textContent ?? "");
const numbers = (): number[] => people().map((p) => Number(p.replace("turn ", "")));

async function open(workspace: string, last: string): Promise<void> {
  unmount = render(<App />).unmount;
  const row = await waitFor(() => [...document.querySelectorAll<HTMLButtonElement>("button.row")].find((b) => b.textContent?.includes(workspace)), "the row");
  row.click();
  await waitFor(() => says(last, stream()), "the last answer", 60_000);
}

/** What is first on the screen: the element and how far below the screen's top it is. */
function firstOnScreen(): { el: Element; top: number } {
  const flat = (el: Element): Element[] => [...el.children].flatMap((c) => (c.matches(".turn-group, .live-tail") ? flat(c) : [c]));
  const el = flat(stream()).find((c) => !c.matches(".earlier-more, .window-gap") && c.getBoundingClientRect().bottom > 0)!;
  return { el, top: el.getBoundingClientRect().top };
}

/** Whether drawn turns fill the screen from its top to its foot, no room for undrawn ones on it. */
function covered(): boolean {
  const drawn = [...stream().querySelectorAll(".turn-group > *")].map((c) => c.getBoundingClientRect());
  const gaps = [...stream().querySelectorAll(".window-gap")].map((g) => g.getBoundingClientRect());
  const height = laid!.height;
  return drawn.some((r) => r.top <= 0) && drawn.some((r) => r.bottom >= height) && gaps.every((g) => g.bottom <= 0 || g.top >= height);
}

describe("a session of a thousand turns that never compacted", () => {
  it("opens with its last turns drawn and not the rest, and stays bounded once laid out", async () => {
    longSession(daemon.seed("/home/ada/long").log, 1000);
    await open("/home/ada/long", "answer 999");

    expect(turns()).toBeLessThanOrEqual(TAIL);
    expect(people()).not.toContain("turn 0");
    expect(people().at(-1)).toBe("turn 999");
    // About 21,000 elements when every turn was drawn.
    expect(stream().querySelectorAll("*").length).toBeLessThan(1000);
    // The room of the turns not drawn is kept above the ones that are.
    expect(stream().querySelector(".window-gap.above")).not.toBeNull();

    laid = layOut(stream());
    await laid.scrollTo(laid.contentHeight());
    expect(people().at(-1)).toBe("turn 999");
    expect(turns()).toBeLessThanOrEqual(TAIL);
  }, 60_000);

  it("draws the turns scrolling reaches, near the top, a screen at a time, and after a drag to the middle", async () => {
    longSession(daemon.seed("/home/ada/long").log, 1000);
    await open("/home/ada/long", "answer 999");
    laid = layOut(stream());

    // The newest turn is in the part that says what arrives; what scrolling draws is not.
    const live = (): Element => stream().querySelector("[aria-live]")!;
    expect(live().querySelector(".turn.person .body")?.textContent).toBe("turn 999");

    await laid.scrollTo(0);
    expect(people()[0]).toBe("turn 0");
    expect(people()).not.toContain("turn 999");
    expect(turns()).toBeLessThanOrEqual(TAIL);
    expect(live().querySelector(".turn-group")).toBeNull();

    // Down a screen at a time: the whole screen is drawn turns, in order with none missing,
    // and what was left far behind is not.
    const first = Math.max(...numbers());
    for (let i = 0; i < 8; i++) {
      await laid.scrollBy(laid.height);
      expect(covered()).toBe(true);
      const now = numbers();
      expect(now.every((n, j) => j === 0 || n === now[j - 1]! + 1)).toBe(true);
    }
    expect(Math.max(...numbers())).toBeGreaterThan(first);
    expect(people()).not.toContain("turn 0");

    // A drag of the scrollbar to the middle lands among the middle turns.
    await laid.scrollTo(laid.contentHeight() / 2);
    const middle = numbers();
    expect(Math.min(...middle)).toBeGreaterThan(300);
    expect(Math.max(...middle)).toBeLessThan(700);
    expect(covered()).toBe(true);
    expect(turns()).toBeLessThanOrEqual(TAIL);
  }, 60_000);

  it("draws the newest turns again and goes to them when a line arrives while the reader is far up", async () => {
    const session = daemon.seed("/home/ada/long");
    longSession(session.log, 1000);
    await open("/home/ada/long", "answer 999");
    laid = layOut(stream());
    await laid.scrollTo(0);
    expect(people()).not.toContain("turn 999");
    scrolled.length = 0;

    session.log.append("user_input", { source: "user", text: "one more line" }, { kind: "user", subject: "local:ada" });
    await waitFor(() => people().includes("one more line"), "the new line drawn");
    expect(people()).not.toContain("turn 0");
    expect(people().at(-2)).toBe("turn 999");
    // Then the transcript goes to its foot, where the line is.
    await waitFor(() => scrolled.some((el) => el.parentElement === stream() && el === stream().lastElementChild), "the foot scrolled to");
  }, 60_000);
});

describe("a session paged back with Earlier", () => {
  it("keeps what is on screen where it was, draws the page above as the reader scrolls to it, and stays bounded", async () => {
    // A thousand turns compacted at the 950th: the tail opens, Earlier brings 500 events (fifty turns) above.
    const session = daemon.seed("/home/ada/compacted");
    longSession(session.log, 1000, { compactAt: 950 });
    await open("/home/ada/compacted", "answer 999");
    laid = layOut(stream());
    await laid.scrollTo(0);
    const before = firstOnScreen();
    expect(stream().querySelector(".earlier-more button")).not.toBeNull();

    stream().querySelector<HTMLButtonElement>(".earlier-more button")!.click();
    await waitFor(() => daemon.pagesAsked.length === 1 && stream().querySelector<HTMLButtonElement>(".earlier-more button")?.disabled === false, "the page in");
    await waitFor(() => stream().querySelector(".window-gap.above"), "the page's room above");
    // What was on screen is still drawn, where it was.
    expect(before.el.isConnected).toBe(true);
    expect(before.el.getBoundingClientRect().top).toBe(before.top);
    expect(turns()).toBeLessThanOrEqual(TAIL);

    // Scrolling up draws the page, the turns before the checkpoint.
    await laid.scrollBy(-laid.height * 2);
    expect(Math.min(...numbers())).toBeLessThan(950);
    await laid.scrollTo(0);
    expect(Math.min(...numbers())).toBeLessThan(910);
    expect(turns()).toBeLessThanOrEqual(TAIL);
  }, 60_000);
});
