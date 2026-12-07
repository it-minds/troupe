// The Files pane (troupe #1471): each entry's size in units and when it last changed; above
// the list, what the session published, from `artifact.list` narrowed to the session and
// asked again as it publishes; and a file chosen in the list read in a dialog that takes
// the stage, read-only: Markdown rendered, source highlighted with its line numbers, a file
// that is not text said so, Escape closing it and the focus going back to its row.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { WebSocket as NodeWebSocket } from "ws";
import { DaemonClient } from "@troupe/client";
import type { FsEntry, SessionView } from "@troupe/client";
import { Files } from "../src/views/Files";
import { FakeDaemon } from "../../../packages/client/test/support/daemon.js";
import { button, render, waitFor } from "./support";

globalThis.WebSocket = NodeWebSocket as unknown as typeof WebSocket;

let daemon: FakeDaemon;
let client: DaemonClient;
let unmount: (() => void) | null = null;

beforeEach(async () => {
  daemon = new FakeDaemon({ osUser: "ada" });
  await daemon.start();
  client = new DaemonClient({ transport: "ws", port: daemon.port, token: daemon.token });
});

afterEach(async () => {
  unmount?.();
  unmount = null;
  client.disconnect();
  await daemon.stop();
});

const twoHoursAgo = new Date(Date.now() - 2 * 3600_000).toISOString();

type Session = ReturnType<FakeDaemon["seed"]>;

async function open(entries: FsEntry[]): Promise<{ view: SessionView; session: Session }> {
  const session = daemon.seed("/home/ada/repo");
  const view = await client.open(session.id, {}, () => undefined);
  // The fake daemon lists nothing; what it lists is the server's, and this is the pane's.
  view.fsList = async () => ({ path: ".", entries });
  return { view, session };
}

const row = (name: string): HTMLButtonElement | null => [...document.querySelectorAll<HTMLButtonElement>(".files .entry")].find((b) => b.querySelector(".name")?.textContent === name) ?? null;
const viewer = (): HTMLElement | null => document.querySelector<HTMLElement>("[role=dialog]");

const artifact = (id: string, title: string, session: string, version: number): Record<string, unknown> => ({
  id,
  title,
  kind: "html",
  visibility: "private",
  mine: true,
  origin: { session_id: session, profile: null, agent: null, where: "laptop" },
  version,
  current: version,
  url: `https://artifacts.example.test/a/${id}/`,
  published_at: twoHoursAgo,
});

describe("the Files list", () => {
  it("says each file's size in units and when it last changed, and no time where the server gave none", async () => {
    const { view } = await open([
      { path: "report.csv", name: "report.csv", kind: "file", size: 40 * 1024, modified: twoHoursAgo },
      { path: "old.txt", name: "old.txt", kind: "file", size: 12 },
    ]);
    unmount = render(<Files view={view} />).unmount;
    const report = await waitFor(() => row("report.csv"), "the file in the list");
    expect(report.querySelector(".size")?.textContent).toBe("40 KiB");
    expect(report.querySelector("time")?.getAttribute("datetime")).toBe(twoHoursAgo);
    expect(report.querySelector("time")?.textContent).toBe("2 h ago");
    const old = row("old.txt")!;
    expect(old.querySelector(".size")?.textContent).toBe("12 bytes");
    expect(old.querySelector("time")).toBeNull();
    expect(document.querySelector(".files")?.textContent).not.toContain("through the plane");
  });

  it("lists what the session published with links, asks again as it publishes, and has no section while there is none", async () => {
    const { view, session } = await open([{ path: "a.md", name: "a.md", kind: "file", size: 3 }]);
    daemon.artifacts = [artifact("art-other", "Another session's", "20261201T090000-zzzzzz", 1)];
    unmount = render(<Files view={view} artifacts={client} />).unmount;
    await waitFor(() => row("a.md"), "the list");
    await waitFor(() => daemon.calls.some((c) => c.method === "artifact.list"), "the session's artifacts asked for");
    expect(daemon.calls.find((c) => c.method === "artifact.list")?.params).toMatchObject({ session_id: session.id });
    expect(document.querySelector(".files .published")).toBeNull();
    expect(document.body.textContent).not.toContain("Published");

    // The session publishes two.
    daemon.artifacts.push(artifact("art-page", "Weekly numbers", session.id, 1), artifact("art-notes", "Release notes", session.id, 3));
    session.log.append("tool_call_completed", { call_id: "c-1", name: "publish_artifact", ok: true, content: "published", artifact: { id: "art-notes", version: 3 } });
    const section = await waitFor(() => document.querySelector<HTMLElement>(".files .published"), "the Published section");
    const links = [...section.querySelectorAll<HTMLAnchorElement>("a")];
    expect(links.map((a) => a.textContent)).toEqual(["Weekly numbers", "Release notes"]);
    expect(links.map((a) => a.getAttribute("href"))).toEqual(["https://artifacts.example.test/a/art-page/", "https://artifacts.example.test/a/art-notes/"]);
    expect(section.textContent).toContain("version 3");
    expect(section.textContent).toContain("2 h ago");
    expect(section.textContent).not.toContain("Another session's");
  });

  it("has no Published section where nothing lists artifacts", async () => {
    const { view } = await open([{ path: "a.md", name: "a.md", kind: "file", size: 3 }]);
    unmount = render(<Files view={view} artifacts={client} />).unmount;
    await waitFor(() => daemon.calls.some((c) => c.method === "artifact.list"), "the session's artifacts asked for");
    await waitFor(() => row("a.md"), "the list");
    expect(document.querySelector(".files .published")).toBeNull();
  });

  it("shows the state a page kept under its artifact, with its size, version and who saved it, and opens it as JSON", async () => {
    const { view, session } = await open([{ path: "a.md", name: "a.md", kind: "file", size: 3 }]);
    daemon.artifacts = [artifact("art-page", "Weekly numbers", session.id, 1), artifact("art-notes", "Release notes", session.id, 2)];
    daemon.artifactStates.set("art-page", { artifact: "art-page", document: { done: ["milk"] }, version: 4, updated_by: { subject: "bo", display_name: "Bo" }, updated_at: twoHoursAgo });
    unmount = render(<Files view={view} artifacts={client} />).unmount;
    const line = await waitFor(() => document.querySelector<HTMLElement>(".files .published .artifact-state"), "the state line");
    expect(document.querySelectorAll(".files .published .artifact-state").length).toBe(1);
    expect(line.closest("li")?.textContent).toContain("Weekly numbers");
    expect(line.textContent).toContain("version 4");
    expect(line.textContent).toContain("saved by Bo");
    expect(line.textContent).toContain("30 bytes");

    button("state.json")!.click();
    const dialog = await waitFor(() => viewer(), "the viewer");
    await waitFor(() => (dialog.textContent?.includes("milk") ? dialog : null), "the document");
    expect(dialog.textContent).toContain(".troupe/artifacts/art-page/state.json");
  });
});

describe("the file viewer", () => {
  it("opens a file in a dialog with its path, size and time at its head, Markdown rendered", async () => {
    daemon.files.set("docs/plan.md", "# The plan\n\nShip **on Friday**.\n");
    const { view } = await open([{ path: "docs/plan.md", name: "plan.md", kind: "file", size: 32, modified: twoHoursAgo }]);
    unmount = render(<Files view={view} />).unmount;
    (await waitFor(() => row("plan.md"), "the file")).click();
    const dialog = await waitFor(viewer, "the viewer");
    expect(dialog.getAttribute("aria-label")).toBe("plan.md");
    const md = await waitFor(() => dialog.querySelector<HTMLElement>(".md"), "the Markdown rendered");
    // The size the read gave, once it is in, beside the path and the time.
    const head = dialog.querySelector<HTMLElement>(".file-viewer-head")!;
    expect(head.querySelector(".path")?.textContent).toBe("docs/plan.md");
    expect(head.textContent).toContain("32 bytes");
    expect(head.querySelector("time")?.textContent).toBe("2 h ago");
    expect(md.querySelector("strong")?.textContent).toBe("on Friday");
    expect(md.textContent).toContain("The plan");
    expect(md.textContent).not.toContain("# The plan");
    // Read-only: nothing to type in, nothing to save.
    expect(dialog.querySelector("textarea, input, [contenteditable]")).toBeNull();
    expect(button("Save", dialog)).toBeNull();
  });

  it("highlights source with its line numbers", async () => {
    daemon.files.set("main.py", "def hello():\n    return 'hi'\n");
    const { view } = await open([{ path: "main.py", name: "main.py", kind: "file", size: 30 }]);
    unmount = render(<Files view={view} />).unmount;
    (await waitFor(() => row("main.py"), "the file")).click();
    const pre = await waitFor(() => viewer()?.querySelector<HTMLElement>("pre.numbered.highlighted"), "the source highlighted");
    expect([...pre.querySelectorAll(".n")].map((n) => n.textContent)).toEqual(["1", "2"]);
    expect(pre.querySelector(".hl-keyword")?.textContent).toBe("def");
  });

  it("shows a CSV as written, and says a file that is not text is not, with its size and nothing else", async () => {
    daemon.files.set("t.csv", "a,b\n1,2\n");
    daemon.files.set("blob.bin", "PK\u0000\u0003");
    const { view } = await open([
      { path: "t.csv", name: "t.csv", kind: "file", size: 8 },
      { path: "blob.bin", name: "blob.bin", kind: "file", size: 4 },
    ]);
    unmount = render(<Files view={view} />).unmount;
    (await waitFor(() => row("t.csv"), "the file")).click();
    const pre = await waitFor(() => viewer()?.querySelector<HTMLElement>(".file-viewer-body pre"), "the CSV");
    expect(pre.textContent).toBe("a,b\n1,2\n");
    expect(pre.classList.contains("numbered")).toBe(false);
    button("Close", viewer()!)!.click();
    await waitFor(() => viewer() === null, "closed");

    row("blob.bin")!.click();
    await waitFor(() => viewer()?.textContent?.includes("This is not a text file. It is 4 bytes."), "said not text");
    expect(viewer()!.querySelector("pre")).toBeNull();
  });

  it("closes on Escape and gives the focus back to the file's row", async () => {
    daemon.files.set("notes.txt", "hello\n");
    const { view } = await open([{ path: "notes.txt", name: "notes.txt", kind: "file", size: 6 }]);
    unmount = render(<Files view={view} />).unmount;
    const r = await waitFor(() => row("notes.txt"), "the file");
    r.focus();
    r.click();
    const dialog = await waitFor(viewer, "the viewer");
    await waitFor(() => dialog.querySelector(".file-viewer-body pre")?.textContent === "hello\n", "the text");
    expect(dialog.contains(document.activeElement)).toBe(true);
    dialog.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
    await waitFor(() => viewer() === null, "closed by Escape");
    expect(document.activeElement).toBe(r);
  });
});
