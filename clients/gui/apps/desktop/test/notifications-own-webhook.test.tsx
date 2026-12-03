// A webhook of the person's own on the Notifications page (troupe #1347): added with a name,
// an address and a preset, its signing key shown once; off for every event until they turn
// one on; tested and removed in place; the fourth refused with a line saying the limit. A
// plane without them offers no form and is asked nothing of them.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import type { JSX } from "react";
import { NOTIFY_EVENTS } from "@troupe/client";
import type { AuthSession } from "@troupe/client";
import { resetNotifications, usePlaneNotifications } from "../src/notify";
import { NotificationSettings } from "../src/views/Notifications";
import { render, says, sees, seesButton, sleep, type, waitFor } from "./support";

interface Own {
  name: string;
  url: string;
  preset: string;
}

/** A plane that keeps a person's own webhooks as the plane does: three at most, each opt-in. */
function planeAuth(opts: { own?: boolean } = {}): { auth: AuthSession; asked: Array<[string, Record<string, unknown>]>; own: Own[]; on: Set<string> } {
  const asked: Array<[string, Record<string, unknown>]> = [];
  const own: Own[] = [];
  const on = new Set<string>();
  let n = 0;
  const answer = (): unknown => ({
    instances: ["app", "push", ...own.map((o) => o.name)],
    kinds: ["app", "push", ...own.map((o) => o.name)],
    events: NOTIFY_EVENTS.map((event) => ({ event, channels: { app: true, push: true, ...Object.fromEntries(own.map((o) => [o.name, on.has(`${event}:${o.name}`)])) } })),
    webhooks: own.map((o) => ({ name: o.name, scope: "person", team: null, state: "ok", default_on: false, handle: null, label: o.name.split(".")[0], host: new URL(o.url).hostname, preset: o.preset, template: null, gone_reason: null, key_version: 1 })),
    ...(opts.own === false ? {} : { own_most: 3 }),
  });
  const auth = {
    rpc: async (method: string, params: Record<string, unknown> = {}): Promise<unknown> => {
      asked.push([method, params]);
      if (method === "initialize") return { capabilities: { notifications: true, notification_webhooks: true, ...(opts.own === false ? {} : { notification_own_webhooks: true }) } };
      if (method === "me.notifications") return answer();
      if (method === "me.notifications.set") {
        const key = `${String(params["event"])}:${String(params["instance"])}`;
        if (params["enabled"]) on.add(key);
        else on.delete(key);
        return answer();
      }
      if (method === "me.notifications.channel.put") {
        const c = params["channel"] as Record<string, string>;
        if (c["url"]?.includes("127.0.0.1")) throw new Error("the address is loopback, which the platform does not post to");
        if (own.length >= 3) throw new Error("you have 3 webhooks of your own, the most a person may have: remove one to add another");
        own.push({ name: `${c["name"]}.0000000${++n}`, url: c["url"]!, preset: c["preset"] ?? "troupe" });
        return { ...(answer() as object), channel: own.at(-1)!.name, created: true, secret: "whsec_c2VjcmV0" };
      }
      if (method === "me.notifications.channel.delete") {
        own.splice(
          own.findIndex((o) => o.name === params["name"]),
          1,
        );
        return answer();
      }
      if (method === "me.notifications.test") return { preview: "{}", delivered: true, reason: null };
      throw new Error(`not asked for: ${method}`);
    },
  } as unknown as AuthSession;
  return { auth, asked, own, on };
}

function Page({ auth }: { auth: AuthSession }): JSX.Element {
  usePlaneNotifications(auth);
  return <NotificationSettings auth={auth} local={false} />;
}

let unmount: (() => void) | null = null;
const show = (auth: AuthSession): void => void ({ unmount } = render(<Page auth={auth} />));
const channel = (label: string): HTMLElement | null => document.querySelector<HTMLElement>(`section.channel[aria-label="The channel ${label}"]`);
const field = (label: string): HTMLInputElement => document.querySelector<HTMLInputElement>(`[aria-label="${label}"]`)!;

async function add(name: string, url: string, preset = "slack"): Promise<void> {
  type(field("A name for your webhook"), name);
  type(field("Your webhook's address"), url);
  type(document.querySelector<HTMLSelectElement>('[aria-label="What your webhook is"]')!, preset);
  (await seesButton("Add it")).click();
}

beforeEach(() => {
  localStorage.clear();
  resetNotifications();
});

afterEach(() => {
  unmount?.();
  unmount = null;
});

describe("a webhook of the person's own on the Notifications page", () => {
  it("is added with the slack preset, its key shown once, and off until an event is turned on", async () => {
    const { auth, asked, own, on } = planeAuth();
    show(auth);
    await sees("A webhook that posts to you alone");
    await add("slack-dm", "https://hooks.slack.com/services/T0/B0/xyz");
    await waitFor(() => channel("slack-dm"), "the new channel");
    expect(asked.find(([m]) => m === "me.notifications.channel.put")?.[1]).toEqual({ channel: { name: "slack-dm", url: "https://hooks.slack.com/services/T0/B0/xyz", preset: "slack" } });
    await sees("Its signing key, shown this once: whsec_c2VjcmV0");
    await sees("yours, posting to hooks.slack.com", channel("slack-dm")!);
    // Never the URL itself, which is the credential that posts there.
    expect(says("/services/T0/B0/xyz")).toBe(false);

    const waiting = channel("slack-dm")!.querySelector<HTMLButtonElement>('button[data-event="waiting"]')!;
    expect(waiting.getAttribute("aria-pressed")).toBe("false");
    waiting.click();
    await waitFor(() => on.has(`waiting:${own[0]!.name}`), "waiting turned on");
    await waitFor(() => channel("slack-dm")!.querySelector('button[data-event="waiting"]')!.getAttribute("aria-pressed") === "true", "it to show on");

    (await seesButton("Send me a test", channel("slack-dm")!)).click();
    await sees("slack-dm took a sample", channel("slack-dm")!);
    expect(asked.some(([m, p]) => m === "me.notifications.test" && p["instance"] === own[0]!.name)).toBe(true);
  });

  it("takes three, then says the limit in place of the form; a removed one makes room", async () => {
    const { auth } = planeAuth();
    show(auth);
    await sees("A webhook that posts to you alone");
    for (const name of ["one", "two", "three"]) {
      await add(name, `https://hooks.slack.com/services/${name}`);
      await waitFor(() => channel(name), name);
    }
    await sees("You have 3 webhooks of your own, the most a person may have: remove one to add another.");
    expect(document.querySelector('[aria-label="A name for your webhook"]')).toBeNull();

    (await seesButton("Remove", channel("two")!)).click();
    await waitFor(() => !channel("two"), "two to go");
    await waitFor(() => document.querySelector('[aria-label="A name for your webhook"]'), "the form back");
  });

  it("says the plane's refusal under the form, and adds nothing", async () => {
    const { auth, own } = planeAuth();
    show(auth);
    await sees("A webhook that posts to you alone");
    await add("local", "http://127.0.0.1/hook");
    await sees("It was not added: the address is loopback, which the platform does not post to.");
    expect(own).toEqual([]);
  });

  it("offers no form, and asks nothing of them, on a plane without them", async () => {
    const { auth, asked } = planeAuth({ own: false });
    show(auth);
    await sleep(80);
    expect(says("A webhook that posts to you alone")).toBe(false);
    expect(asked.some(([m]) => m.startsWith("me.notifications.channel"))).toBe(false);
  });
});
