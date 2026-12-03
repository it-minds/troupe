// The person's browsers on the Notifications page (troupe #1315, #1347), moved there from
// Your triggers: this browser's switch, offered only where the plane sends Web Push and the
// browser takes it, and every browser of the person's the plane pushes to, each named and
// removed by its id, after which nothing is pushed to it (the plane's push tests hold that).

import { afterEach, describe, expect, it } from "vitest";
import type { PushAbout, PushDevice, PushSubscriptionWire } from "@troupe/client";
import { Devices } from "../src/views/Devices";
import type { PushSource } from "../src/views/Devices";
import type { BrowserPush, PushState } from "../src/push";
import { render, says, sees, seesButton, sleep, type, waitFor } from "./support";

describe("the switch on the Notifications page", () => {
  let unmount: (() => void) | null = null;
  afterEach(() => {
    unmount?.();
    unmount = null;
  });

  const subscription: PushSubscriptionWire = { endpoint: "https://fcm.googleapis.com/fcm/send/abc", keys: { p256dh: "BCVx", auth: "BTBZ" } };

  function plane(about: PushAbout) {
    const kept: string[] = [];
    const forgotten: string[] = [];
    const removed: string[] = [];
    let devices = about.devices;
    const source: PushSource = {
      about: async () => ({ ...about, ...(devices ? { devices } : {}) }),
      subscribe: async (s) => void kept.push(s.endpoint),
      unsubscribe: async (endpoint) => void forgotten.push(endpoint),
      remove: async (id) => {
        removed.push(id);
        devices = devices?.filter((d) => d.id !== id);
      },
      name: async (id, name) => (devices = devices!.map((d) => (d.id === id ? { ...d, name: name || null } : d))),
    };
    return { source, kept, forgotten, removed };
  }

  function browser(start: PushState, answer: PushSubscriptionWire | "denied" = subscription) {
    const asked: string[] = [];
    let state = start;
    const push: BrowserPush = {
      state: async () => state,
      subscribe: async (key) => {
        asked.push(key);
        if (answer !== "denied") state = "on";
        return answer;
      },
      unsubscribe: async () => {
        state = "off";
        return subscription.endpoint;
      },
    };
    return { push, asked };
  }

  it("is not offered while the plane has Web Push off, or where the browser has no push", async () => {
    const off = plane({ enabled: false, public_key: null });
    ({ unmount } = render(<Devices source={off.source} browser={browser("off").push} />));
    await sleep(50);
    expect(says("With the app closed")).toBe(false);
    unmount();

    const on = plane({ enabled: true, public_key: "BKey" });
    ({ unmount } = render(<Devices source={on.source} browser={null} />));
    await sleep(50);
    expect(says("With the app closed")).toBe(false);
  });

  it("subscribes this browser with the plane's key, and forgets it again", async () => {
    const on = plane({ enabled: true, public_key: "BKey" });
    const here = browser("off");
    ({ unmount } = render(<Devices source={on.source} browser={here.push} />));
    await sees("With the app closed");

    (await seesButton("Tell this browser")).click();
    await waitFor(() => on.kept.length === 1, "the plane to keep the subscription");
    expect(here.asked).toEqual(["BKey"]);
    expect(on.kept).toEqual([subscription.endpoint]);
    await waitFor(() => (document.querySelector('button[aria-pressed="true"]')?.textContent ?? "").startsWith("Tell this browser"), "it to say it is on");

    (await seesButton("Only while it is open")).click();
    await waitFor(() => on.forgotten.length === 1, "the plane to forget it");
    expect(on.forgotten).toEqual([subscription.endpoint]);
  });

  it("says where the browser's settings refuse it, and keeps nothing", async () => {
    const on = plane({ enabled: true, public_key: "BKey" });
    const here = browser("off", "denied");
    ({ unmount } = render(<Devices source={on.source} browser={here.push} />));
    (await seesButton("Tell this browser")).click();
    await sees("will not ask again");
    expect(on.kept).toEqual([]);
  });

  it("lists the person's browsers by the name they gave, else by browser, and names and removes one", async () => {
    const devices: PushDevice[] = [
      { id: "dev-1", name: "Phone", service: "fcm.googleapis.com", added_at: new Date(Date.now() - 86_400_000).toISOString() },
      { id: "dev-2", name: null, service: "updates.push.services.mozilla.com", added_at: new Date().toISOString() },
    ];
    const on = plane({ enabled: true, public_key: "BKey", devices });
    // A desktop shell has no push of its own, and still lists the person's other browsers.
    ({ unmount } = render(<Devices source={on.source} browser={null} />));
    const rows = () => [...document.querySelectorAll<HTMLElement>("li.browser h3")].map((h) => h.textContent ?? "");
    await waitFor(() => rows().length === 2, "both browsers");
    expect(rows()[0]).toMatch(/^Phone told through fcm\.googleapis\.com/);
    expect(rows()[1]).toMatch(/^A Firefox browser told through updates\.push\.services\.mozilla\.com/);
    expect(says("Tell this browser")).toBe(false);

    const second = document.querySelectorAll<HTMLElement>("li.browser")[1]!;
    type(second.querySelector<HTMLInputElement>("input")!, "Laptop");
    (await seesButton("Keep the name", second)).click();
    await waitFor(() => rows()[1]?.startsWith("Laptop") ?? false, "the new name");

    const first = document.querySelectorAll<HTMLElement>("li.browser")[0]!;
    (await seesButton("Remove", first)).click();
    await waitFor(() => rows().length === 1, "the phone to go");
    expect(on.removed).toEqual(["dev-1"]);
    expect(rows()[0]).toMatch(/^Laptop/);
  });

  it("says where no browser of the person's is told yet", async () => {
    const on = plane({ enabled: true, public_key: "BKey", devices: [] });
    ({ unmount } = render(<Devices source={on.source} browser={null} />));
    await sees("No browser of yours is told yet");
  });
});
