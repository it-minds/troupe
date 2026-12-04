// A session that compacted opens from its latest checkpoint (troupe #1182): the summary of
// what came before as a quote, then the turns after it, and nothing before it until Earlier
// pages it in, a page at a time, drawn above what was on screen without moving it; a line
// that arrives while a page is on its way goes under the tail. A session that never
// compacted opens from its first event, as it did.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { WebSocket as NodeWebSocket } from "ws";
import { App } from "../src/App";
import { holdPlace } from "../src/anchor";
import { FakeDaemon } from "../../../packages/client/test/support/daemon.js";
import { SUMMARY, longSession } from "../../../packages/client/test/support/long.js";
import { layOut, readThrough, render, says, sleep, startOnTheList, waitFor } from "./support";
import type { LaidOut } from "./support";

Element.prototype.scrollIntoView = function scrollIntoView() {};
globalThis.WebSocket = NodeWebSocket as unknown as typeof WebSocket;

let daemon: FakeDaemon;
let unmount: (() => void) | null = null;
let laid: LaidOut | null = null;

beforeEach(async () => {
  localStorage.clear();
  localStorage.setItem("troupe.pref.localOnly", "yes");
  startOnTheList();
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
const earlierButton = (): HTMLButtonElement | null => document.querySelector<HTMLButtonElement>(".earlier-more button");
// The transcript draws the turns near the reader, so what it holds is read by scrolling
// through it, top to bottom, on a screen laid out for jsdom.
const people = (): Promise<string[]> => readThrough(laid!, stream(), () => [...stream().querySelectorAll(".turn.person .body")].map((b) => b.textContent ?? ""));
// What the person typed and the whole text, in one pass: a pass over a session paged back
// scrolls a hundred screens and takes seconds, and four of them ran past the test's time
// on a busy machine.
async function transcript(): Promise<{ people: string[]; text: string }> {
  const seen = await readThrough(laid!, stream(), () => [
    ...[...stream().querySelectorAll(".turn.person .body")].map((b) => `person\u0000${b.textContent ?? ""}`),
    ...[...stream().querySelectorAll(".turn-group")].map((g) => `group\u0000${g.textContent ?? ""}`),
  ]);
  const of = (kind: string): string[] => seen.filter((s) => s.startsWith(`${kind}\u0000`)).map((s) => s.slice(kind.length + 1));
  return { people: of("person"), text: of("group").join("\n") };
}

async function until(check: () => Promise<boolean>, what: string): Promise<void> {
  const deadline = Date.now() + 10_000;
  while (!(await check())) {
    if (Date.now() > deadline) throw new Error(`timed out waiting for ${what}`);
    await sleep(20);
  }
}

// A page of history is in once the daemon was asked for it and Earlier, disabled from the
// click while it is on its way, can be pressed again. Waited on that rather than by reading
// the transcript through at every look: each read scrolls the whole of it a screen at a
// time, seconds of work under load, and a wait made of them ran past the test's time.
async function pageDrawn(pages: number): Promise<void> {
  await waitFor(() => daemon.pagesAsked.length === pages && earlierButton()?.disabled === false, `page ${pages} drawn`);
}

async function open(workspace: string, last: string): Promise<void> {
  unmount = render(<App />).unmount;
  const row = await waitFor(() => [...document.querySelectorAll<HTMLButtonElement>("button.row")].find((b) => b.textContent?.includes(workspace)), "the row");
  row.click();
  await waitFor(() => says(last, stream()), "the last answer");
  laid = layOut(stream());
}

describe("a session that compacted", () => {
  it("opens with the summary and the turns after its checkpoint, and pages back to its start", async () => {
    // Sixty turns of ten events; compacted after the 55th, its checkpoint at the rest after the 56th.
    const session = daemon.seed("/home/ada/compacted");
    longSession(session.log, 60, { compactAt: 55 });
    const checkpoint = session.log.latestCheckpoint()!;
    const through = Number(checkpoint.data["through"]);
    await open("/home/ada/compacted", "answer 59");

    expect(daemon.subscribedFrom.filter((s) => s.sessionId === session.id).map((s) => s.from)).toEqual(["checkpoint"]);
    const summary = stream().querySelector(".earlier")!;
    expect(summary.textContent).toContain("Earlier, summarised");
    expect(summary.querySelector("blockquote")!.textContent).toContain("Each turn read");
    expect(summary.textContent).not.toContain("`lib/`");
    // Only the tail is drawn: the turns after `through`, none from before it.
    expect(await people()).toEqual(["turn 56", "turn 57", "turn 58", "turn 59"]);

    earlierButton()!.click();
    await pageDrawn(1);
    expect(daemon.pagesAsked).toEqual([through + 1]);
    // In order, above the summary: the five hundred events before the checkpoint's `through`, and not the start.
    const paged = session.log.events.filter((e) => e.type === "user_input" && e.seq > through - 500 && e.seq <= through).map((e) => String(e.data["text"]));
    expect(paged[0]).not.toBe("turn 0");
    const first = await transcript();
    expect(first.people).toEqual([...paged, "turn 56", "turn 57", "turn 58", "turn 59"]);
    const text = first.text;
    expect(text.indexOf("answer 55")).toBeLessThan(text.indexOf("Earlier, summarised"));

    earlierButton()!.click();
    await waitFor(() => earlierButton() === null, "the start reached");
    const whole = await transcript();
    expect(whole.people.slice(0, 7)).toEqual(["turn 0", "turn 1", "turn 2", "turn 3", "turn 4", "turn 5", "turn 6"]);
    expect(daemon.pagesAsked).toHaveLength(2);
    // The summary stays where the checkpoint is, between the history and the tail.
    expect(SUMMARY).toContain("answered with its number");
    const all = whole.text;
    expect(all.indexOf("answer 55")).toBeLessThan(all.indexOf("answered with its number"));
    expect(all.indexOf("answered with its number")).toBeLessThan(all.indexOf("answer 56"));
  });

  it("puts a line that arrives while a page is on its way under the tail, not with the page", async () => {
    const session = daemon.seed("/home/ada/compacted");
    longSession(session.log, 60, { compactAt: 55 });
    await open("/home/ada/compacted", "answer 59");

    daemon.delayMs["session.events"] = 300;
    earlierButton()!.click();
    await waitFor(() => earlierButton()?.disabled, "the page asked for");
    session.log.append("user_input", { source: "user", text: "one more thing" }, { kind: "user", subject: "local:ada" });
    await until(async () => (await people()).includes("one more thing"), "the live line");
    await pageDrawn(1);
    const after = await people();
    expect(after).toContain("turn 10");
    expect(after.at(-1)).toBe("one more thing");
    expect(after.at(-2)).toBe("turn 59");
  });
});

describe("a session that never compacted", () => {
  it("opens from its first event as before, with no summary and nothing earlier to read", async () => {
    const session = daemon.seed("/home/ada/short");
    longSession(session.log, 5);
    await open("/home/ada/short", "answer 4");
    expect(await people()).toEqual(["turn 0", "turn 1", "turn 2", "turn 3", "turn 4"]);
    expect(stream().querySelector(".earlier")).toBeNull();
    expect(earlierButton()).toBeNull();
    expect(daemon.pagesAsked).toEqual([]);
  });
});

describe("the reader's place", () => {
  // jsdom lays nothing out, so where each child is is said here: the container at 100, the
  // children 50 high from where the content starts, which a page drawn above moves down.
  function laidOut(container: HTMLElement, above: () => number): void {
    container.getBoundingClientRect = () => ({ top: 100, bottom: 600 }) as DOMRect;
    [...container.children].forEach((c, i) => {
      (c as HTMLElement).getBoundingClientRect = () => {
        const top = 100 - container.scrollTop + above() + i * 50;
        return { top, bottom: top + 50 } as DOMRect;
      };
    });
  }

  it("keeps the first entry on screen where it was when a page is drawn above it", () => {
    const container = document.createElement("div");
    container.innerHTML = `<p class="earlier-more">Earlier</p><section>a</section><section>b</section><section>c</section>`;
    document.body.append(container);
    let above = 0;
    laidOut(container, () => above);
    container.scrollTop = 30;
    const restore = holdPlace(container);
    const before = container.children[1]!.getBoundingClientRect().top;
    above = 1200; // a page of history drawn above
    restore();
    expect(container.children[1]!.getBoundingClientRect().top).toBe(before);
    expect(container.scrollTop).toBe(1230);
    container.remove();
  });
});
