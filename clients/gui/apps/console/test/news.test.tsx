// Platform news in the console: a platform admin writes a message for everybody behind a
// preview, sees it in the list with its state, changes it and retires it, each recorded in
// the audit; nobody else is shown the page. And what's new: the line said once after the
// console's version changed, and the notes it and the version at the map's foot open.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { RELEASE_TAG_WORDS, entriesBy, newsFrom } from "@troupe/client";
import { App } from "../src/App";
import { ownNotes, resetReleaseNotes } from "../src/views/ReleaseNotes";
import { PEOPLE, button, field, freshBrowser, render, says, sees, seesButton, seesField, signedInAs, startFake, type, visit, waitFor } from "./support";
import type { FakeDeployment } from "./support";

let fake: FakeDeployment;
let unmount: (() => void) | null = null;

beforeEach(async () => {
  freshBrowser();
  resetReleaseNotes();
  fake = await startFake();
  visit("#/news");
});

afterEach(async () => {
  unmount?.();
  unmount = null;
  await fake.stop();
});

const row = (title: string): HTMLElement | null => document.querySelector<HTMLElement>(`.news-row[aria-label="${title}"]`);
const shownTo = (subject: string): string[] => newsFrom((fake.plane.rpcAs(subject, "me.news", {}) as { result: unknown }).result).news.map((n) => n.title);

describe("platform news", () => {
  it("writes a message behind a preview, lists it as showing, and everybody is shown it", async () => {
    await signedInAs(fake, PEOPLE.alice);
    unmount = render(<App />).unmount;
    await sees("No news yet");

    (await seesButton("Write a message")).click();
    type(await seesField("Title"), "Maintenance on Friday");
    type(field("Message")!, "From **18:00**, for ten minutes.");
    // Blank times are now, and until somebody retires it.
    expect((field("Show from") as HTMLInputElement).value).toBe("");
    expect((field("Retire at") as HTMLInputElement).value).toBe("");
    (await seesButton("Preview")).click();
    await sees("Everybody with Troupe open is shown it at once");
    await sees("It shows until somebody retires it here.");
    // Nothing is sent before the confirmation.
    expect(shownTo("carol@example.com")).toEqual([]);

    (await seesButton("Publish")).click();
    await waitFor(() => row("Maintenance on Friday"), "the message's row");
    await sees("showing", () => row("Maintenance on Friday"));
    await sees("0 people put it away", () => row("Maintenance on Friday"));
    await sees("Recorded in the audit as");
    expect(shownTo("carol@example.com")).toEqual(["Maintenance on Friday"]);
    expect(fake.admin.audit.at(-1)?.action).toBe("news.put");
  });

  it("shows how a message is shown and schedules one for later, refusing an end before its start", async () => {
    await signedInAs(fake, PEOPLE.alice);
    unmount = render(<App />).unmount;
    (await seesButton("Write a message")).click();
    type(await seesField("Title"), "Sign in again before Monday");
    type(field("How it is shown")!, "important");
    await sees("answered before anything else");
    type(field("Show from")!, "2099-01-02T08:00");
    type(field("Retire at")!, "2099-01-01T08:00");
    await sees("After the time it shows from.");
    await waitFor(() => button("Preview")?.disabled, "Preview held back");

    type(field("Retire at")!, "2099-01-03T08:00");
    (await seesButton("Preview")).click();
    await sees("Nobody is shown it before");
    (await seesButton("Publish")).click();
    await sees("scheduled", () => row("Sign in again before Monday"));
    await sees("important", () => row("Sign in again before Monday"));
    expect(shownTo("carol@example.com")).toEqual([]);
  });

  it("changes a message, sending only what moved, and retires it for everybody", async () => {
    fake.admin.news.seed({ title: "A new profile", body: "It reads the web." });
    fake.plane.rpcAs("carol@example.com", "me.news.dismiss", { id: fake.admin.news.messages[0]!.id });
    await signedInAs(fake, PEOPLE.alice);
    unmount = render(<App />).unmount;
    await sees("1 person put it away", () => row("A new profile"));

    button("Change", row("A new profile")!)!.click();
    type(await seesField("Title"), "A new profile, research");
    (await seesButton("Preview")).click();
    await sees("People who already put it away are not shown it again.");
    (await seesButton("Apply")).click();
    await waitFor(() => row("A new profile, research"), "the changed row");
    expect(fake.admin.audit.at(-1)?.detail).toEqual({ title: { from: "A new profile", to: "A new profile, research" } });
    expect(shownTo("bob@example.com")).toEqual(["A new profile, research"]);

    button("Retire", row("A new profile, research")!)!.click();
    await sees("It leaves the app of everybody who has it open, now.");
    button("Retire", row("A new profile, research")!.querySelector<HTMLElement>(".wide")!)!.click();
    await waitFor(() => row("A new profile, research")?.querySelector(".status")?.textContent?.includes("retired"), "the row retired");
    expect(shownTo("bob@example.com")).toEqual([]);
    expect(fake.admin.audit.at(-1)?.action).toBe("news.retire");
    // Retired, it may be changed, and not retired again.
    expect(button("Retire", row("A new profile, research")!)).toBeNull();
  });

  it("is a platform admin's page: a team admin is not shown it, by the map or by its address", async () => {
    await signedInAs(fake, PEOPLE.bob);
    unmount = render(<App />).unmount;
    await sees("That page is for platform administrators.");
    expect([...document.querySelectorAll(".rail .map a")].map((a) => a.textContent)).not.toContain("News");
  });
});

describe.runIf(ownNotes() !== null)("what's new in the console", () => {
  const notes = ownNotes()!;
  const banner = (): HTMLElement | null => document.querySelector<HTMLElement>(".banner.whats-new");
  const dialog = (): HTMLElement | null => document.querySelector<HTMLElement>('[role="dialog"]');

  it("is said once, opens the release's notes by tag, and a chip keeps one tag", async () => {
    await signedInAs(fake, PEOPLE.carol);
    unmount = render(<App />).unmount;
    await sees(`Troupe ${notes.version}`, banner);
    button("Read the notes", banner()!)!.click();
    const box = await waitFor(dialog, "the notes");
    expect(banner()).toBeNull();
    const groups = (): string[] => [...box.querySelectorAll<HTMLElement>(".notes-group")].map((g) => g.getAttribute("aria-label") ?? "");
    const all = entriesBy(notes);
    expect(groups()).toEqual(all.map((g) => RELEASE_TAG_WORDS[g.tag].label));

    const last = all.at(-1)!;
    [...box.querySelectorAll<HTMLButtonElement>(".notes-filter button")].find((b) => b.textContent?.includes(RELEASE_TAG_WORDS[last.tag].label))!.click();
    await waitFor(() => groups().length === 1, "one tag kept");
    expect(box.querySelectorAll(".notes-group li").length).toBe(last.entries.length);

    document.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
    await waitFor(() => dialog() === null, "the notes shut");
    // Read, it is not said again; the version at the map's foot opens the notes.
    expect(banner()).toBeNull();
    unmount();
    unmount = render(<App />).unmount;
    const version = await seesButton(`console ${__TROUPE_VERSION__}`);
    expect(banner()).toBeNull();
    version.click();
    await waitFor(dialog, "the notes again");
  });

  it("is put away with Dismiss, for this version", async () => {
    await signedInAs(fake, PEOPLE.carol);
    unmount = render(<App />).unmount;
    await sees(`Troupe ${notes.version}`, banner);
    button("Dismiss", banner()!)!.click();
    await waitFor(() => banner() === null, "the line gone");
    expect(says("Read the notes")).toBe(false);
    expect(localStorage.getItem("troupe.console.whats" + "new.seen")).toBe(notes.version);
  });
});
