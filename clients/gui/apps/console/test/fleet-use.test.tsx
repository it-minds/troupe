// How a profile's pods were used, on its page: the plane's record of a row a minute, read
// with `admin.fleet.history` for the period a person picks, drawn as a line and the figures
// the period comes to, and a pod's memory and CPU by the sessions on it.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { freshBrowser, opener, recordCalls, says, sees, seesButton, startFake, waitFor } from "./support";
import type { FakeDeployment } from "./support";

let fake: FakeDeployment;

beforeEach(async () => {
  freshBrowser();
  fake = await startFake();
});

afterEach(async () => {
  close();
  await fake.stop();
});

const { open, close } = opener(() => fake);

const use = (): HTMLElement | null => document.querySelector<HTMLElement>(".fleet-use");

describe("how a profile was used", () => {
  it("draws the last day, a point a minute, with what it comes to", async () => {
    const { calls, restore } = recordCalls();
    try {
      await open("#/profiles/dev/usage");
      await sees("How it was used");
      await sees("Sessions at once", use);
      await sees("a point a minute", use);
      await sees("for 30 days (the setting fleet_history_days)", use);
      await sees("Waited for a place", use);
      await sees("A pod's memory and CPU by the sessions on it", use);
      expect(use()!.querySelector("svg.fleet-spark polyline.running")).not.toBeNull();
      expect(calls.filter((c) => c.method === "admin.fleet.history")).toHaveLength(1);
    } finally {
      restore();
    }
  });

  it("asks again for thirty days, each point half an hour", async () => {
    await open("#/profiles/dev/usage");
    await sees("a point a minute", use);
    (await seesButton("Last 30 days")).click();
    await sees("each point the most in 30 minutes", use);
    expect((await seesButton("Last 30 days")).getAttribute("aria-pressed")).toBe("true");
    expect((await seesButton("Last day")).getAttribute("aria-pressed")).toBe("false");
  });

  it("says when nothing is recorded, and that its pods reported no memory where they did not", async () => {
    fake.admin.fleetRecords["dev"] = {
      profile: "dev",
      from: "2026-11-19T10:00:00Z",
      to: "2026-11-20T10:00:00Z",
      step_minutes: 1,
      kept_days: 7,
      minutes: [],
      summary: { minutes: 0 },
      by_sessions: [],
    };
    await open("#/profiles/dev/usage");
    await sees("Nothing recorded in the last day");
    await sees("for 7 days");

    fake.admin.fleetRecords["dev"] = {
      profile: "dev",
      from: "2026-11-19T10:00:00Z",
      to: "2026-11-20T10:00:00Z",
      step_minutes: 1,
      kept_days: 30,
      minutes: [{ at: "2026-11-19T10:00:00Z", minutes: 1, pods: 1, wanted: 1, capacity: 4, active: 4, pending: 1, turns: 2, ceiling: 4, scale_ups: 1, scale_downs: 0, waits: 1, wait_ms_max: 41_000, refused: 1 }],
      summary: {
        minutes: 1,
        peak_active: 4,
        typical_active: 4,
        peak_turns: 2,
        typical_turns: 2,
        peak_pods: 1,
        minutes_at_ceiling: 1,
        pod_hours: 0,
        session_hours: 0.1,
        turn_hours: 0,
        fill: 1,
        scale_ups: 1,
        scale_downs: 0,
        starts: 0,
        start_ms_typical: null,
        start_ms_max: 0,
        waits: 1,
        wait_ms_typical: 41_000,
        wait_ms_max: 41_000,
        refused: 1,
      },
      by_sessions: [{ sessions: 4, pod_minutes: 1, memory_bytes_peak: null, memory_bytes_typical: null, cpu_millicores_peak: null, cpu_millicores_typical: null }],
    };
    (await seesButton("Last 7 days")).click();
    await sees("1 minute of 1 minute at 4 at once", use);
    await sees("1 session, typically 41 s, at most 41 s", use);
    await sees("100 % of their places", use);
    await sees("Its pods reported no memory or CPU", use);
    await waitFor(() => says("1 time up, 0 times down"), "the scaling");
  });
});
