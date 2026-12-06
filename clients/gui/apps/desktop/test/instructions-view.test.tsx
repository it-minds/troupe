// A session's instructions view (troupe #55): a backstage pane that lists every layer the
// session's next prompt is read from, in order, each with where it came from and its
// version — the organisation's memory, a team's, a worker profile's, the person's own
// instruction file, the repository's — as the terminal UI's `/context` does. A save on the
// plane that reached the running session is a line in the transcript, and the pane reads
// the layers again. A team session's pane is its pod's answer, with the documents its
// activation carried. Nothing on it changes anything.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { WebSocket as NodeWebSocket } from "ws";
import { webTokenStore } from "@troupe/client";
import { App } from "../src/App";
import { FakeDaemon } from "../../../packages/client/test/support/daemon.js";
import { startHarness } from "../../../packages/client/test/support/harness.js";
import type { Harness } from "../../../packages/client/test/support/harness.js";
import { button, render, sees, seesButton, showBackstage, startOnTheList, waitFor } from "./support";

Element.prototype.scrollIntoView = function scrollIntoView() {};
globalThis.WebSocket = NodeWebSocket as unknown as typeof WebSocket;

let daemon: FakeDaemon;
let harness: Harness | null = null;
let unmount: (() => void) | null = null;

beforeEach(async () => {
  localStorage.clear();
  startOnTheList();
  daemon = new FakeDaemon({ osUser: "alice" });
  await daemon.start();
  location.hash = `#daemon=${daemon.port}:${daemon.token}`;
});

afterEach(async () => {
  unmount?.();
  unmount = null;
  location.hash = "";
  await harness?.stop();
  harness = null;
  await daemon.stop();
});

const backstage = (): HTMLElement => document.querySelector<HTMLElement>(".backstage")!;

const memory = (scope: string, name: string | null, version: number, label: string) => ({
  scope, path: name ? `memory:${scope}/${name}` : `memory:${scope}`, size: 30, chars: 30, budget: 8192, status: "whole",
  hash: `sha256:${scope}${version}`, version, name, label,
});

const layers = (organisation: number) => ({
  budget: 16000,
  used: 60,
  searched: ["/home/alice/.config/troupe", "/home/alice/notes"],
  files: [
    memory("organisation", null, organisation, "the organisation's memory"),
    memory("team", "design", 5, "the team design's memory"),
    { scope: "user", path: "/home/alice/.config/troupe/AGENTS.md", size: 20, chars: 20, budget: 16000, status: "whole", hash: "sha256:aaaaaaaa11" },
    { scope: "root", path: "/home/alice/notes/AGENTS.md", size: 20, chars: 20, budget: 16000, status: "whole", hash: "sha256:bbbbbbbb22" },
    { scope: "root", path: "/home/alice/notes/CLAUDE.md", size: 0, chars: 0, budget: 16000, status: "skipped", reason: "not read: run troupe onboard", hash: null },
  ],
  memory_from: { source: "https://plane.example.test", fetched_at: "2026-10-23T09:00:00Z" },
});

/** The pane's rows, as `layer | what | version | read`, a row's notes after its what. */
function rows(): string[] {
  return [...backstage().querySelectorAll("tbody tr")].map((tr) => [...tr.querySelectorAll("td")].map((td) => td.textContent ?? "").join(" | "));
}

const YOURS_HERE = "Your own instructions on the plane are read and changed in Memory. Open Memory";

describe("a session on this computer", () => {
  it("lists every layer in order with its version and when it is read, and reads them again when a save reaches the session", async () => {
    localStorage.setItem("troupe.pref.localOnly", "yes");
    const three = layers(3);
    daemon.instructions = {
      ...three,
      files: [...three.files, { scope: "brief", path: "/home/alice/notes/.troupe/memory.md", size: 20, chars: 20, budget: 6000, status: "whole", hash: "sha256:cccccccc33" }],
    };
    const session = daemon.seed("/home/alice/notes");
    for (const id of ["k1", "k2"]) {
      session.log.append("tool_call_started", { call_id: id, name: "skill", args: {} }, undefined, ["root"]);
      session.log.append("tool_call_completed", { call_id: id, name: "skill", content: "", ok: true, skill: "release-notes" }, undefined, ["root"]);
    }

    unmount = render(<App />).unmount;
    const row = await waitFor(
      () => [...document.querySelectorAll<HTMLButtonElement>("button.row")].find((b) => b.textContent?.includes("/home/alice/notes")),
      "the session's row",
    );
    row.click();
    (await showBackstage(), await waitFor(() => button("Instructions", backstage()), "the Instructions tab")).click();

    await sees("the organisation's memory");
    await sees("release-notes, read 2 times");
    expect(rows()).toEqual([
      "Agent | buildits definition |  | at session start",
      "Organisation | the organisation's memory | version 3 | next turn",
      "Team | the team design's memory | version 5 | next turn",
      `Yours | AGENTS.md${YOURS_HERE} | aaaaaaaa | next turn`,
      "Repository | AGENTS.md | bbbbbbbb | next turn",
      "Repository | CLAUDE.mdnot read: run troupe onboard |  | next turn",
      "Project | .troupe/memory.mdwhole | cccccccc | next turn",
      "Skills read | release-notes, read 2 times |  | when an agent asks for it",
    ]);
    const pane = [...backstage().querySelectorAll("section")].find((s) => s.querySelector("h3")?.textContent === "Instructions")!;
    // A file is written short of the repository, its whole path its title; no word but instructions.
    expect([...pane.querySelectorAll("code")].map((c) => c.getAttribute("title"))).toContain("/home/alice/notes/.troupe/memory.md");
    expect(pane.textContent).not.toMatch(/\bbrief\b/i);
    expect(pane.textContent).toContain("Read says when the session picks up a change.");
    // Nothing on it changes anything: its one button goes to the Memory view.
    expect(pane.querySelectorAll("input, select, textarea")).toHaveLength(0);
    expect([...pane.querySelectorAll("button")].map((b) => b.textContent)).toEqual(["Open Memory"]);

    // A save on the plane reached the session: its turn says so, and the pane follows.
    daemon.instructions = layers(4);
    const message = "The organisation's memory changed: the organisation's memory is now version 4 (it was 3). Read from this turn on.";
    session.log.append("memory_changed", { changes: [{ scope: "organisation", name: null, from: 3, to: 4 }], message });

    await sees(message);
    await waitFor(() => rows()[1]?.includes("version 4"), "the pane to read the layers again");
  });
});

// #55's user level: the person's own memory is listed as its own layer, and read and changed
// in the app's Memory view, which the pane links to; nothing is edited here.
describe("your own memory", () => {
  it("is listed as its own layer, and the pane opens the Memory view for it", async () => {
    localStorage.setItem("troupe.pref.localOnly", "yes");
    daemon.instructions = {
      ...layers(3),
      files: [memory("organisation", null, 3, "the organisation's memory"), { ...memory("person", null, 2, "your own memory"), path: "memory:user" }],
    };
    daemon.seed("/home/alice/notes");
    unmount = render(<App />).unmount;
    const row = await waitFor(
      () => [...document.querySelectorAll<HTMLButtonElement>("button.row")].find((b) => b.textContent?.includes("/home/alice/notes")),
      "the session's row",
    );
    row.click();
    (await showBackstage(), await waitFor(() => button("Instructions", backstage()), "the Instructions tab")).click();

    await sees("your own memory");
    expect(rows()[2]).toBe(`Yours | your own memory${YOURS_HERE} | version 2 | next turn`);
    expect(backstage().querySelector("textarea")).toBeNull();
    (await seesButton("Open Memory", backstage())).click();
    await waitFor(() => document.querySelector(".memory-screen"), "the Memory view");
  });
});

describe("a team session", () => {
  it("lists what its pod reads, the memory its activation carried first", async () => {
    harness = await startHarness();
    const plane = harness.plane;
    plane.seed("alice@example.com", { id: "team-1", title: "Plan the release", profile: "dev" });
    await harness.signIn({ store: webTokenStore() });
    localStorage.setItem("troupe.pref.planeUrl", plane.baseUrl);
    localStorage.setItem("troupe.pref.appearance.chosen.alice@example.com", "yes");

    unmount = render(<App />).unmount;
    const row = await waitFor(
      () => [...document.querySelectorAll<HTMLButtonElement>("button.row")].find((b) => b.textContent?.includes("Plan the release")),
      "the team session's row",
    );
    row.click();
    (await showBackstage(), await waitFor(() => button("Instructions", backstage()), "the Instructions tab")).click();

    await sees("the profile dev's memory");
    expect(rows()).toEqual([
      "Agent | buildits definition |  | at session start",
      "Organisation | the organisation's memory | version 3 | next turn",
      "Team | the team engineering's memory | version 2 | next turn",
      "Profile | the profile dev's memory | version 1 | next turn",
      "Yours | none yetYour own instructions on the plane are changed in Memory in the Troupe app, or with troupe memory --edit. |  | next turn",
      "Repository | AGENTS.md | abcdef01 | next turn",
      "Skills read | none yet |  | when an agent asks for it",
    ]);
    // The pod writes its labels and sources in the reader's words, and the app shows them
    // as they came: nothing on the way rewrites them, so nothing of an operator's is left.
    expect(backstage().textContent).not.toMatch(/worker profile|activation/i);
  });
});
