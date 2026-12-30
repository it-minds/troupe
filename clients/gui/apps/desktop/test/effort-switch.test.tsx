// The effort chip beside the agent's (troupe #1520): the model and the effort the next call
// sends, the efforts the ceiling allows behind it, no chip on a server without the method,
// and a refusal said where the choice was made. Driven against the fake daemon.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { WebSocket as NodeWebSocket } from "ws";
import { FakeDaemon } from "../../../packages/client/test/support/daemon.js";
import { effortSource, effortWords, EffortSwitch } from "../src/views/EffortSwitch";
import type { SessionEffort } from "@troupe/client";
import { createRoot } from "react-dom/client";
import { act } from "react";
import { sees, sessionOpener, startOnTheList, type, waitFor } from "./support";

Element.prototype.scrollIntoView = function scrollIntoView() {};
globalThis.WebSocket = NodeWebSocket as unknown as typeof WebSocket;

let daemon: FakeDaemon;

const chip = (): HTMLButtonElement | null => document.querySelector<HTMLButtonElement>('.composer button[aria-label="Reasoning effort"]');
const options = (): HTMLButtonElement[] => [...document.querySelectorAll<HTMLButtonElement>('[role="listbox"][aria-label="Efforts"] [role="option"]')];

const answer = (effort: Partial<SessionEffort["effort"]> = {}, temperature: number | null = null): SessionEffort => ({
  model: "gpt-4o",
  effort: { chosen: null, value: null, source: null, takes: true, limit: null, limit_source: null, choices: ["low"], ...effort },
  temperature: { chosen: temperature, value: temperature, takes: true },
});

async function command(line: string): Promise<void> {
  if (!document.querySelector(".palette")) document.querySelector<HTMLButtonElement>('.composer button[aria-label="Commands"]')!.click();
  const field = await waitFor(() => document.querySelector<HTMLInputElement>('.palette input[aria-label="Command"]'), "the commands");
  type(field, line);
  await waitFor(() => document.querySelector('.palette .row[aria-selected="true"] .name')?.textContent === `/${line.split(" ")[0]}`, `the /${line} row`);
  field.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
}

const { open, close } = sessionOpener(() => daemon);

beforeEach(async () => {
  localStorage.clear();
  localStorage.setItem("troupe.pref.localOnly", "yes");
  startOnTheList();
  daemon = new FakeDaemon({ osUser: "ada" });
  await daemon.start();
  location.hash = `#daemon=${daemon.port}:${daemon.token}`;
});

afterEach(async () => {
  close();
  location.hash = "";
  await daemon.stop();
});

describe("the effort chip", () => {
  it("shows the model alone with no value, and the effort once one is chosen", async () => {
    daemon.effortModel = { ...daemon.effortModel, limit: "medium", limitSource: "organisation" };
    daemon.seed("/home/ada/release");
    await open("/home/ada/release");

    const button = await waitFor(chip, "the chip");
    expect(button.textContent).toBe("claude-opus-5-6 ▾");
    button.click();
    await waitFor(() => options().length > 0, "the efforts");
    expect(options().map((o) => o.textContent)).toEqual(["The model's default", "none", "minimal", "low", "medium"]);
    await sees("Your organisation allows reasoning effort up to medium.");

    options().at(-1)!.click();
    await waitFor(() => chip()?.textContent === "claude-opus-5-6·medium ▾", "the chip's effort");
    await sees("Reasoning effort is now medium.");
    expect(daemon.calls.find((c) => c.method === "session.effort.set")!.params["effort"]).toBe("medium");
  });

  it("says a refusal where the choice was made", async () => {
    daemon.seed("/home/ada/release");
    await open("/home/ada/release");
    (await waitFor(chip, "the chip")).click();
    await waitFor(() => options().length > 0, "the efforts");
    daemon.effortModel = { ...daemon.effortModel, reasons: false };
    options().find((o) => o.textContent === "high")!.click();
    await sees("claude-opus-5-6 does not reason, so it takes no reasoning effort.");
  });

  it("asks again when the session's agent is switched", async () => {
    const session = daemon.seed("/home/ada/release");
    await open("/home/ada/release");
    await waitFor(chip, "the chip");
    daemon.effortModel = { ...daemon.effortModel, name: "gpt-4o", takesTemperature: true };
    session.log.append("profile_switched", { from: "build", to: "plan" }, { kind: "user", subject: "ada" });
    await waitFor(() => chip()?.textContent?.startsWith("gpt-4o"), "the new model");
  });

  it("is not there on a server without the method", async () => {
    daemon.effortUnknown = true;
    daemon.seed("/home/ada/release");
    await open("/home/ada/release");
    await waitFor(() => daemon.calls.some((c) => c.method === "session.effort.get"), "the question");
    await waitFor(() => document.querySelector('.composer button[aria-label="Agent"]'), "the composer");
    expect(chip()).toBeNull();
  });
});

describe("the chip's words", () => {
  it("names the effort and the temperature in force, and where the effort comes from", () => {
    expect(effortWords(answer())).toEqual([]);
    expect(effortWords(answer({ value: "high" }, 0.2))).toEqual(["high", "temperature 0.2"]);
    expect(effortSource(answer())).toBe("The model's own default.");
    expect(effortSource(answer({ chosen: "high", value: "high", source: "session" }))).toBe("Set in this session.");
    expect(effortSource(answer({ value: "medium", source: "model" }))).toBe("The model's setting.");
    expect(effortSource(answer({ chosen: "high", value: "medium", source: "session" }))).toBe("medium, held from high by the limit.");
  });

  it("does not open for somebody who can only read the session", async () => {
    const host = document.createElement("div");
    document.body.appendChild(host);
    const root = createRoot(host);
    await act(async () =>
      root.render(<EffortSwitch view={{ effort: answer({ value: "high" }), setEffort: async () => undefined }} canChange={false} open={true} onOpen={() => undefined} />),
    );
    expect(host.querySelector("button")!.disabled).toBe(true);
    expect(host.querySelector('[role="listbox"]')).toBeNull();
    expect(document.querySelector('[role="listbox"]')).toBeNull();
    await act(async () => root.unmount());
    host.remove();
  });
});

describe("/effort and /temperature", () => {
  it("set the effort, open the dialog alone, and say why a temperature is refused", async () => {
    daemon.seed("/home/ada/release");
    await open("/home/ada/release");
    await waitFor(chip, "the chip");

    await command("effort low");
    await sees("Reasoning effort is now low.");

    await command("effort");
    await waitFor(() => options().length > 0, "the efforts");
    [...document.querySelectorAll("button")].find((b) => b.textContent === "Close")!.click();

    await waitFor(() => !document.querySelector(".palette") && options().length === 0, "both shut");
    await command("temperature 0.2");
    await sees("claude-opus-5-6 takes no temperature.");
  });
});
