// What the app says over whatever screen is up: platform news from the organisation, one
// message at a time, and "What's new" once after an update. A message is a card, an
// important one a dialog; Dismiss is kept on the plane and Later in this window; a plane
// without news is asked nothing. The release notes are the build's own: said once a
// version, grouped by tag, filtered by the chips, shut with Escape.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { RELEASES, RELEASE_TAG_WORDS, entriesBy, releasesUpTo } from "@troupe/client";
import type { AuthSession } from "@troupe/client";
import { forgetNews, noticeNews } from "../src/news";
import { prefs } from "../src/shell";
import { Notices } from "../src/views/Notices";
import { ownNotes, resetReleaseNotes } from "../src/views/ReleaseNotes";
import { button, render, says, sees, seesButton, sleep, waitFor } from "./support";

interface Message {
  id: string;
  title: string;
  body?: string;
  tone?: "info" | "important";
  retire_at?: string | null;
}

/** A sign-in to a plane that keeps news as the plane does, or one from before it did. */
function planeAuth(messages: Message[], opts: { before?: boolean; refuse?: boolean } = {}): { auth: AuthSession; asked: Array<[string, unknown]>; messages: Message[] } {
  const asked: Array<[string, unknown]> = [];
  const answer = (): unknown => ({
    news: messages.map((m) => ({ body: "", tone: "info", show_from: "2026-12-02T08:00:00Z", retire_at: null, by: "Bo Example", ...m })),
    next_at: null,
  });
  const auth = {
    rpc: async (method: string, params: Record<string, unknown> = {}): Promise<unknown> => {
      asked.push([method, params]);
      if (method === "initialize") return { capabilities: opts.before ? { notifications: true } : { notifications: true, news: true } };
      if (opts.before) throw new Error("method_not_found");
      if (method === "me.news") return answer();
      if (method === "me.news.dismiss") {
        if (opts.refuse) throw new Error("the plane is away");
        messages.splice(
          messages.findIndex((m) => m.id === params["id"]),
          1,
        );
        return answer();
      }
      throw new Error(`not asked for: ${method}`);
    },
  } as unknown as AuthSession;
  return { auth, asked, messages };
}

let unmount: (() => void) | null = null;
const show = (auth: AuthSession | null): void => void ({ unmount } = render(<Notices auth={auth} />));
const card = (): HTMLElement | null => document.querySelector<HTMLElement>(".notices .notice:not(.whats-new)");
const dialog = (): HTMLElement | null => document.querySelector<HTMLElement>('[role="dialog"]');
const nudge = (): HTMLElement | null => document.querySelector<HTMLElement>(".notice.whats-new");
const escape = (): void => void document.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
const own = ownNotes();

beforeEach(() => {
  localStorage.clear();
  forgetNews();
  // An install that has seen this version's notes, so the news is alone unless a test says otherwise.
  resetReleaseNotes(own?.version ?? "");
});

afterEach(() => {
  unmount?.();
  unmount = null;
});

describe("news from the organisation", () => {
  it("shows a message as a card, one at a time with a count, and dismisses it on the plane", async () => {
    const plane = planeAuth([
      { id: "n-1", title: "The platform is upgraded on Friday", body: "Sessions **sleep** for ten minutes." },
      { id: "n-2", title: "A new profile" },
    ]);
    show(plane.auth);
    await sees("The platform is upgraded on Friday", card);
    // A card over the app, not a dialog: nothing is blocked.
    expect(dialog()).toBeNull();
    expect(card()!.querySelector("strong")?.textContent).toBe("sleep");
    await sees("1 of 2", card()!);
    await sees("From Bo Example", card()!);
    expect(says("A new profile")).toBe(false);

    button("Dismiss", card()!)!.click();
    await sees("A new profile", card);
    expect(plane.asked.at(-1)).toEqual(["me.news.dismiss", { id: "n-1" }]);
    await sees("2 of 2", card()!);

    button("Dismiss", card()!)!.click();
    await waitFor(() => card() === null, "the last card gone");
    expect(plane.messages).toEqual([]);
  });

  it("puts a message off with Later, in this window and without asking the plane", async () => {
    const plane = planeAuth([{ id: "n-1", title: "Read me some time" }]);
    show(plane.auth);
    await sees("Read me some time", card);
    const before = plane.asked.length;
    button("Later", card()!)!.click();
    await waitFor(() => card() === null, "the card put off");
    expect(plane.asked.length).toBe(before);
    expect(plane.messages.length).toBe(1);
    // The plane saying it again does not bring it back before the app starts again.
    noticeNews(await plane.auth.rpc("me.news"));
    await sleep(30);
    expect(card()).toBeNull();
  });

  it("keeps a message, saying why, where the plane does not take the dismissal", async () => {
    const plane = planeAuth([{ id: "n-1", title: "Still here" }], { refuse: true });
    show(plane.auth);
    await sees("Still here", card);
    button("Dismiss", card()!)!.click();
    await sees("It was not put away", card);
    await sees("Still here", card()!);
  });

  it("shows an important message in a dialog, first, and Escape puts it off", async () => {
    const plane = planeAuth([
      { id: "n-2", title: "Sign in again before Monday", tone: "important" },
      { id: "n-1", title: "A new profile" },
    ]);
    show(plane.auth);
    const box = await waitFor(dialog, "the dialog");
    expect(box.getAttribute("aria-modal")).toBe("true");
    await sees("Important news", box);
    await sees("Sign in again before Monday", box);
    // Its way out has the focus, and it is named by its title.
    expect(document.activeElement?.textContent).toBe("Dismiss");
    expect(document.getElementById(box.getAttribute("aria-labelledby")!)?.textContent).toBe("Sign in again before Monday");
    expect(card()).toBeNull();

    escape();
    await sees("A new profile", card);
    expect(dialog()).toBeNull();
    expect(plane.messages.length).toBe(2);
  });

  it("does not take the focus from somebody typing when an important message arrives", async () => {
    const field = document.createElement("textarea");
    document.body.append(field);
    try {
      const plane = planeAuth([]);
      show(plane.auth);
      await waitFor(() => plane.asked.some(([m]) => m === "me.news"), "the news asked");
      field.focus();
      noticeNews({ news: [{ id: "n-9", title: "Read this now", tone: "important", show_from: "2026-12-02T08:00:00Z", retire_at: null }], next_at: null });
      await waitFor(dialog, "the dialog");
      expect(document.activeElement).toBe(field);
    } finally {
      field.remove();
    }
  });

  it("shows what the watch tells it, and lets a message go when its end comes", async () => {
    const plane = planeAuth([]);
    show(plane.auth);
    await waitFor(() => plane.asked.some(([m]) => m === "me.news"), "the news asked");
    expect(card()).toBeNull();

    noticeNews({ news: [{ id: "n-3", title: "Told on the watch", tone: "info", show_from: "2026-12-02T08:00:00Z", retire_at: new Date(Date.now() + 400).toISOString() }], next_at: null });
    await sees("Told on the watch", card);
    // Nothing is sent when the time passes: the app asks again then, and the message is gone.
    const asks = plane.asked.filter(([m]) => m === "me.news").length;
    await waitFor(() => card() === null, "the message gone at its end");
    await waitFor(() => plane.asked.filter(([m]) => m === "me.news").length > asks, "the plane asked again");
  });

  it("asks a plane from before news nothing, and shows nothing signed out", async () => {
    const older = planeAuth([{ id: "n-1", title: "Never shown" }], { before: true });
    show(older.auth);
    await waitFor(() => older.asked.length > 0, "its initialize asked");
    await sleep(50);
    expect(older.asked.map(([m]) => m)).toEqual(["initialize"]);
    expect(card()).toBeNull();
    unmount?.();

    show(null);
    await sleep(30);
    expect(card()).toBeNull();
  });
});

describe.runIf(own !== null)("what's new", () => {
  const notes = own!;

  it("is said once after the version changed, and reading the notes is seeing them", async () => {
    resetReleaseNotes("0.1.0");
    show(null);
    await sees(`What's new in ${notes.version}`, nudge);
    await sees(notes.title, nudge()!);
    expect(dialog()).toBeNull();

    button("Read the notes", nudge()!)!.click();
    const box = await waitFor(dialog, "the notes");
    await sees(`Troupe ${notes.version}`, box);
    expect(nudge()).toBeNull();
    expect(prefs.get("whatsnew.seen")).toBe(notes.version);

    escape();
    await waitFor(() => dialog() === null, "the notes shut");
    // Shut, it is not said again: here, or when the app next starts.
    expect(nudge()).toBeNull();
    unmount?.();
    show(null);
    await sleep(30);
    expect(nudge()).toBeNull();
  });

  it("is said to an install that kept nothing, and Dismiss puts it away for the version", async () => {
    resetReleaseNotes("");
    show(null);
    await sees(`What's new in ${notes.version}`, nudge);
    button("Dismiss", nudge()!)!.click();
    await waitFor(() => nudge() === null, "the line gone");
    expect(dialog()).toBeNull();
    expect(prefs.get("whatsnew.seen")).toBe(notes.version);
  });

  it("lists the release's entries by tag, and a chip keeps one tag", async () => {
    resetReleaseNotes("0.1.0");
    show(null);
    (await seesButton("Read the notes")).click();
    const box = await waitFor(dialog, "the notes");
    const groups = (): string[] => [...box.querySelectorAll<HTMLElement>(".notes-group")].map((g) => g.getAttribute("aria-label") ?? "");
    const all = entriesBy(notes);
    expect(groups()).toEqual(all.map((g) => RELEASE_TAG_WORDS[g.tag].label));
    expect(box.querySelectorAll(".notes-group li").length).toBe(notes.entries.length);
    // Every entry says its headline, and each group is headed by its tag's chip: a glyph and a word.
    await sees(notes.entries[0]!.headline.replace(/[`*]/g, ""), box);
    expect(box.querySelector(".notes-group h2 .pill")?.textContent).toContain(RELEASE_TAG_WORDS[all[0]!.tag].label);

    const last = all.at(-1)!;
    const chip = [...box.querySelectorAll<HTMLButtonElement>(".notes-filter button")].find((b) => b.textContent?.includes(RELEASE_TAG_WORDS[last.tag].label))!;
    expect(chip.textContent).toContain(String(last.entries.length));
    chip.click();
    await waitFor(() => groups().length === 1, "one tag kept");
    expect(groups()).toEqual([RELEASE_TAG_WORDS[last.tag].label]);
    expect(chip.getAttribute("aria-pressed")).toBe("true");
    expect(box.querySelectorAll(".notes-group li").length).toBe(last.entries.length);

    button("All", box.querySelector<HTMLElement>(".notes-filter")!)!.click();
    await waitFor(() => groups().length === all.length, "every tag back");
  });

  it("offers the releases before this one behind a picker, and never a later one", async () => {
    resetReleaseNotes("0.1.0");
    show(null);
    (await seesButton("Read the notes")).click();
    const box = await waitFor(dialog, "the notes");
    const shown = releasesUpTo(RELEASES, notes.version);
    const picker = box.querySelector<HTMLSelectElement>("select");
    expect(shown[0]!.version).toBe(notes.version);
    if (shown.length < 2) {
      expect(picker).toBeNull();
      return;
    }
    expect([...picker!.options].map((o) => o.value)).toEqual(shown.map((r) => r.version));
    picker!.value = shown[1]!.version;
    picker!.dispatchEvent(new Event("change", { bubbles: true }));
    await sees(`Troupe ${shown[1]!.version}`, box);
    await sees(shown[1]!.title, box);
  });
});
