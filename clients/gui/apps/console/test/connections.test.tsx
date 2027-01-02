// Connections: everybody's own at the top, removed there once more asked and naming the
// triggers that then run without it, through no administrative call for a member; below,
// for a platform admin, who has connected what and since when, and which triggers name it.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { PEOPLE, button, freshBrowser, opener, recordCalls, sees, startFake, waitFor } from "./support";
import type { FakeDeployment } from "./support";

let fake: FakeDeployment;
let restore: (() => void) | null = null;

beforeEach(async () => {
  freshBrowser();
  fake = await startFake();
});

afterEach(async () => {
  close();
  restore?.();
  restore = null;
  await fake.stop();
});

const { open, close } = opener(() => fake);
const yours = (): HTMLElement | null => document.querySelector<HTMLElement>('[aria-label="Yours"]');

describe("Connections", () => {
  it("shows a member their own and removes one, through no administrative call", async () => {
    fake.plane.seedConnection(PEOPLE.carol.subject, { server: "mail", connected: true, updated_at: "2027-01-01T10:00:00Z" });
    const recorded = recordCalls();
    restore = recorded.restore;
    await open("#/connections", PEOPLE.carol);

    await sees("Connected since 1 Jan 2027", yours);
    button("Remove", yours()!)!.click();
    const asked = await waitFor(() => yours()?.querySelector<HTMLElement>('[role="group"]'), "Remove asked once more");
    expect(asked.textContent).toContain("Remove your Mail connection?");
    button("Remove", asked)!.click();
    await sees("Not connected", yours);
    expect(document.body.textContent).not.toContain("Everybody's");
    const methods = recorded.calls.map((c) => c.method).filter((m): m is string => m !== null);
    expect(methods).toEqual(expect.arrayContaining(["me.connections.list", "me.connections.delete"]));
    expect(methods.filter((m) => m.startsWith("admin.") && m !== "admin.teams.list")).toEqual([]);
  });

  it("shows a platform admin everybody's below their own", async () => {
    fake.plane.seedConnection(PEOPLE.alice.subject, { server: "mail" });
    await open("#/connections");
    await sees("Everybody's", () => document.body);
  });
});
