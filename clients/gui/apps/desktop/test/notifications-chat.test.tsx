// The Notifications page's chat channels (troupe #1346): each webhook channel an
// administrator made for the organisation or one of the person's teams, off until they turn
// an event on unless it was made on for everybody, with their handle there and a sample sent
// to it. A platform without them shows no such section and is asked nothing of them.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import type { JSX } from "react";
import { NOTIFY_EVENTS } from "@troupe/client";
import type { AuthSession } from "@troupe/client";
import { resetNotifications, usePlaneNotifications } from "../src/notify";
import { NotificationSettings } from "../src/views/Notifications";
import { render, sees, sleep, waitFor } from "./support";

/** A plane with two chat channels: the core team's in Teams, and the organisation's, gone. */
function planeAuth(opts: { webhooks?: boolean; test?: { delivered: boolean; reason: string | null } } = {}): { auth: AuthSession; asked: Array<[string, Record<string, unknown>]> } {
  const asked: Array<[string, Record<string, unknown>]> = [];
  const on = new Set<string>();
  const handles = new Map<string, string>();
  const answer = (): unknown => ({
    instances: ["app", "push", "core-teams", "everyone-chat"],
    kinds: ["app", "push", "core-teams", "everyone-chat"],
    events: NOTIFY_EVENTS.map((event) => ({ event, channels: { app: true, push: true, "core-teams": on.has(`${event}:core-teams`), "everyone-chat": false } })),
    webhooks: [
      { name: "core-teams", scope: "team", team: "core", state: "ok", default_on: false, handle: handles.get("core-teams") ?? null },
      { name: "everyone-chat", scope: "organisation", team: null, state: "gone", default_on: false, handle: null },
    ],
  });
  const auth = {
    rpc: async (method: string, params: Record<string, unknown> = {}): Promise<unknown> => {
      asked.push([method, params]);
      if (method === "initialize") return { capabilities: { notifications: true, ...(opts.webhooks === false ? {} : { notification_webhooks: true }) } };
      if (method === "me.notifications") return answer();
      if (method === "me.notifications.set") {
        const key = `${String(params["event"])}:${String(params["instance"])}`;
        if (params["enabled"]) on.add(key);
        else on.delete(key);
        return answer();
      }
      if (method === "me.notifications.handle.set") {
        handles.set(String(params["instance"]), String(params["handle"]));
        return answer();
      }
      if (method === "me.notifications.test") return { preview: "{}", ...(opts.test ?? { delivered: true, reason: null }) };
      throw new Error(`not asked for: ${method}`);
    },
  } as unknown as AuthSession;
  return { auth, asked };
}

function Page({ auth }: { auth: AuthSession }): JSX.Element {
  usePlaneNotifications(auth);
  return <NotificationSettings auth={auth} local={false} />;
}

let unmount: (() => void) | null = null;
const show = (auth: AuthSession): void => void ({ unmount } = render(<Page auth={auth} />));
const channel = (name: string): HTMLElement | null => document.querySelector<HTMLElement>(`section.channel[aria-label="The channel ${name}"]`);
const buttonIn = (within: HTMLElement, label: string): HTMLButtonElement => [...within.querySelectorAll<HTMLButtonElement>("button")].find((b) => b.textContent?.trim() === label)!;

beforeEach(() => {
  localStorage.clear();
  resetNotifications();
});

afterEach(() => {
  unmount?.();
  unmount = null;
});

describe("the Notifications page's chat channels", () => {
  it("lists each channel the person may choose, every event off until they turn it on", async () => {
    const { auth, asked } = planeAuth();
    show(auth);
    const core = await waitFor(() => channel("core-teams"), "the core team's channel");
    await sees("the team core's channel", core);
    const rows = [...core.querySelectorAll<HTMLButtonElement>("button.option")];
    expect(rows.map((b) => b.dataset["event"])).toEqual([...NOTIFY_EVENTS]);
    expect(rows.every((b) => b.getAttribute("aria-pressed") === "false")).toBe(true);

    core.querySelector<HTMLButtonElement>('button[data-event="waiting"]')!.click();
    await waitFor(() => core.querySelector('button[data-event="waiting"]')?.getAttribute("aria-pressed") === "true", "waiting turned on");
    expect(asked).toContainEqual(["me.notifications.set", { event: "waiting", instance: "core-teams", enabled: true }]);
  });

  it("keeps the person's handle there, and sends them a test", async () => {
    const { auth, asked } = planeAuth();
    show(auth);
    const core = await waitFor(() => channel("core-teams"), "the core team's channel");
    const input = core.querySelector<HTMLInputElement>('input[aria-label="Your handle on core-teams"]')!;
    const setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value")!.set!;
    setter.call(input, "ada@example.com");
    input.dispatchEvent(new Event("input", { bubbles: true }));
    buttonIn(core, "Keep it").click();
    await sees("core-teams names you as ada@example.com.", core);
    expect(asked).toContainEqual(["me.notifications.handle.set", { instance: "core-teams", handle: "ada@example.com" }]);

    buttonIn(core, "Send me a test").click();
    await sees("core-teams took a sample, naming you.", core);
  });

  it("says a channel is gone, and sends it no test", async () => {
    const { auth } = planeAuth();
    show(auth);
    const gone = await waitFor(() => channel("everyone-chat"), "the organisation's channel");
    await sees("Gone: it answered that it no longer exists", gone);
    expect(buttonIn(gone, "Send me a test").disabled).toBe(true);
  });

  it("says why a test was not taken", async () => {
    const { auth } = planeAuth({ test: { delivered: false, reason: "hooks.example.com answered 403" } });
    show(auth);
    const core = await waitFor(() => channel("core-teams"), "the core team's channel");
    buttonIn(core, "Send me a test").click();
    await sees("core-teams did not take the sample: hooks.example.com answered 403.", core);
  });

  it("shows no chat channels, says nothing of chat, and asks for none, on a platform without them or with chat_channels off (troupe #1455)", async () => {
    const { auth, asked } = planeAuth({ webhooks: false });
    show(auth);
    await waitFor(() => document.querySelector(".notifications section.from-plane"), "the platform's rows");
    await sleep(50);
    expect(document.querySelector(".notifications section.chat")).toBeNull();
    expect(document.querySelector(".notifications")!.textContent).not.toMatch(/chat/i);
    expect(asked.filter(([m]) => m === "me.notifications").length).toBe(1);
    expect(asked.some(([m]) => m.startsWith("me.notifications.channel") || m === "me.notifications.handle.set" || m === "me.notifications.test")).toBe(false);
  });
});
