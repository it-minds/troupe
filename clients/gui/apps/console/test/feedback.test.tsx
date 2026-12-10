// Feedback in the console: new first, filtered; a team admin sees their team's alone; a row
// opens to the words, the facts and the session, greyed where it was erased, and is read from
// then on; raising it opens a prefilled new-issue link in the administrator's own tab, the
// body left for Copy past the link's limit, and the issue's address pasted back marks it
// raised and tells the person; closing it tells them too. Each is in the audit.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { ISSUE_LINK_LIMIT } from "@troupe/client";
import { App } from "../src/App";
import { ISSUE_REPOSITORY } from "../src/views/Feedback";
import { PEOPLE, field, freshBrowser, render, sees, seesButton, seesField, signedInAs, startFake, type, visit, waitFor } from "./support";
import type { FakeDeployment } from "./support";

let fake: FakeDeployment;
let unmount: (() => void) | null = null;
let opened: string[] = [];

beforeEach(async () => {
  freshBrowser();
  fake = await startFake();
  opened = [];
});

afterEach(async () => {
  unmount?.();
  unmount = null;
  await fake.stop();
});

const facts = { client: "desktop", client_version: "0.62.0", plane_version: "0.62.0-beta", profile: "dev", model: "claude-sonnet" };
const rows = (): string[] => [...document.querySelectorAll<HTMLElement>(".feedback-row .name")].map((n) => n.textContent ?? "");

describe("the Feedback page", () => {
  it("lists new rows first and filters them; a team admin sees their team's alone", async () => {
    fake.admin.feedback.seed({ text: "Old and read.", team: "core", state: "read", at: "2026-12-01T10:00:00Z" });
    fake.admin.feedback.seed({ text: "The palette forgets my search.", team: "core", at: "2026-12-02T10:00:00Z" });
    fake.admin.feedback.seed({ text: "Design's own.", team: "design", kind: "session", session_id: "s-1", at: "2026-12-03T10:00:00Z" });
    visit("#/feedback");
    await signedInAs(fake, PEOPLE.alice);
    unmount = render(<App />).unmount;
    await waitFor(() => rows().length === 3, "three rows");
    expect(rows()).toEqual(["Design's own.", "The palette forgets my search.", "Old and read."]);

    type(await seesField("State"), "read");
    await waitFor(() => rows().length === 1, "the read row alone");
    expect(rows()).toEqual(["Old and read."]);
    type(field("State")!, "");
    type(field("Kind")!, "session");
    await waitFor(() => rows().length === 1 && rows()[0] === "Design's own.", "the session report alone");
    unmount();

    // Bob administers design: core's rows are not his to see.
    visit("#/feedback");
    await signedInAs(fake, PEOPLE.bob);
    unmount = render(<App />).unmount;
    await waitFor(() => rows().length === 1, "design's row");
    expect(rows()).toEqual(["Design's own."]);
  });

  it("opens a row to the words, the facts and the session, and reads it", async () => {
    const row = fake.admin.feedback.seed({ text: "It ran the tests twice.", team: "core", kind: "session", session_id: "s-gone", seq: 12, session_erased: true, facts, person: "carol@example.com" });
    visit(`#/feedback/${row.id}`);
    await signedInAs(fake, PEOPLE.alice);
    unmount = render(<App />).unmount;
    await sees("It ran the tests twice.");
    await sees("Client: desktop · Client version: 0.62.0 · Plane version: 0.62.0-beta · Profile: dev · Model: claude-sonnet");
    await sees("s-gone · erased, at turn 12");
    await waitFor(() => fake.admin.feedback.rows[0]?.state === "read", "read once opened");
    await sees("Recorded in the audit as");
    expect(fake.admin.audit.at(-1)?.action).toBe("feedback.read");
  });

  it("raises it through a prefilled link opened in the administrator's own tab, then marks it raised and tells the person", async () => {
    const row = fake.admin.feedback.seed({ text: "Search & replace lost 50% of my edits", team: "core", person: "carol@example.com", facts: { client: "web" } });
    const told: Array<Record<string, unknown>> = [];
    const tell = fake.admin.feedback.onTold;
    fake.admin.feedback.onTold = (subject, payload) => {
      told.push({ subject, ...payload });
      tell(subject, payload);
    };
    visit(`#/feedback/${row.id}`);
    await signedInAs(fake, PEOPLE.alice);
    unmount = render(<App openTab={(url) => opened.push(url)} />).unmount;

    (await seesButton("Raise on GitHub")).click();
    const body = (await seesField("Body")) as HTMLTextAreaElement;
    // The whole text that goes is here, the person's words quoted, and nothing has left.
    expect(body.value).toContain("> Search & replace lost 50% of my edits");
    expect(body.value).toContain("- Client: web");
    expect(opened).toEqual([]);
    type(field("Title")!, "Search & replace loses edits");
    type(field("Labels")!, "bug, gui");

    (await seesButton("Open the new issue on GitHub")).click();
    expect(opened).toHaveLength(1);
    const link = new URL(opened[0]!);
    expect(`${link.origin}${link.pathname}`).toBe(`${ISSUE_REPOSITORY}/issues/new`);
    expect(link.searchParams.get("title")).toBe("Search & replace loses edits");
    expect(link.searchParams.get("body")).toBe(body.value);
    expect(link.searchParams.get("labels")).toBe("bug,gui");
    expect(opened[0]).toContain("title=Search%20%26%20replace%20loses%20edits");
    expect(fake.admin.feedback.rows[0]?.state).not.toBe("raised");

    type(field("The issue's address")!, "https://github.com/example/repo/issues/77");
    (await seesButton("Mark raised")).click();
    await waitFor(() => fake.admin.feedback.rows[0]?.state === "raised", "raised");
    await sees("https://github.com/example/repo/issues/77");
    expect(told).toEqual([expect.objectContaining({ subject: "carol@example.com", event: "feedback", state: "raised", link: "https://github.com/example/repo/issues/77" })]);
    expect(fake.admin.audit.at(-1)?.action).toBe("feedback.raised");
    expect(JSON.stringify(fake.admin.audit)).not.toContain("lost 50%");

    (await seesButton("Close")).click();
    await sees("is told it is closed");
    (await seesButton("Close", document.querySelector(".preview")!)).click();
    await waitFor(() => fake.admin.feedback.rows[0]?.state === "closed", "closed");
    expect(told.at(-1)).toEqual(expect.objectContaining({ state: "closed", link: null }));
    expect(fake.admin.audit.at(-1)?.action).toBe("feedback.closed");
  });

  it("leaves a body too long for the link to be copied, and says so", async () => {
    const row = fake.admin.feedback.seed({ text: "x".repeat(ISSUE_LINK_LIMIT), team: "core" });
    visit(`#/feedback/${row.id}`);
    await signedInAs(fake, PEOPLE.alice);
    unmount = render(<App openTab={(url) => opened.push(url)} />).unmount;
    (await seesButton("Raise on GitHub")).click();
    await sees("The body is too long for a link");
    await seesButton("Copy the body");
    (await seesButton("Open the new issue on GitHub")).click();
    expect(new URL(opened[0]!).searchParams.get("body")).toBeNull();
  });
});
