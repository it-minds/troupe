// A session on this computer whose model cannot be asked: the transcript says where the
// model settings are, because on a first run with no key that is the one thing to do and
// the desktop app is the only client a person may have. The daemon is the fake the
// client's own tests use, with the model error written into the session's log.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { WebSocket as NodeWebSocket } from "ws";
import { App } from "../src/App";
import { FakeDaemon } from "../../../packages/client/test/support/daemon.js";
import { render, says, sees, startOnTheList, waitFor } from "./support";

// jsdom lays nothing out, so it has nothing to scroll; the transcript asks anyway.
Element.prototype.scrollIntoView = function scrollIntoView() {};
// The page's WebSocket: see local-mode.test.tsx.
globalThis.WebSocket = NodeWebSocket as unknown as typeof WebSocket;

let daemon: FakeDaemon;
let unmount: (() => void) | null = null;

beforeEach(async () => {
  localStorage.clear();
  localStorage.setItem("troupe.pref.localOnly", "yes");
  startOnTheList();
  daemon = new FakeDaemon({ osUser: "ada" });
  await daemon.start();
  location.hash = `#daemon=${daemon.port}:${daemon.token}`;
});

afterEach(async () => {
  unmount?.();
  unmount = null;
  location.hash = "";
  await daemon.stop();
});

// Its own open, not support's: the list's one row, open once the view says it is here, then the error.
async function open(reason: string, call: Record<string, unknown> = {}): Promise<void> {
  const session = daemon.seed("/home/ada/project");
  unmount = render(<App />).unmount;
  const row = await waitFor(() => document.querySelector<HTMLButtonElement>("button.row"), "the session in the list");
  row.click();
  // The view says it is here once it listens; the error is the first request's, after that.
  await waitFor(() => daemon.calls.some((c) => c.method === "presence.set"), "the session to be open");
  session.log.append("llm_error", { reason, ...call });
  await waitFor(() => says(`model error: ${reason}`), "the model error");
}

describe("a model error in a session on this computer", () => {
  it("with no key, says where the model settings are", async () => {
    await open("no API key is configured for the provider");
    await sees("Set up a provider on This computer, under Models.");
  });

  it("with a key the provider refused, says where to check it", async () => {
    await open("the provider rejected the credentials (invalid x-api-key)");
    await sees("Check the key on This computer, under Models.");
  });

  it("of any other kind, adds nothing", async () => {
    await open("the model did not answer in time");
    expect(says("This computer, under Models")).toBe(false);
    expect(says("request id")).toBe(false);
  });
});

// What the gateway's operator looks a failed call up by (troupe #1540), under the error.
describe("a failed model call's request id", () => {
  it("is the gateway's where its headers gave one", async () => {
    await open("the model did not answer in time", {
      request_id: "0b9f6c1e-0000-4000-8000-000000000001",
      gateway: { request_id: "gw-call-1" },
      limit: "total",
      received: "headers",
    });
    await sees("Gateway request id gw-call-1");
    expect(says("0b9f6c1e")).toBe(false);
  });

  it("is the one the call was sent with where the gateway gave none, said so", async () => {
    await open("the model did not answer in time", {
      request_id: "0b9f6c1e-0000-4000-8000-000000000002",
      limit: "first_byte",
      received: "none",
    });
    await sees("Request id 0b9f6c1e-0000-4000-8000-000000000002, sent with the call (the gateway gave none)");
  });
});
