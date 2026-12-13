// Ask the plane: Overview's card for the plane's own model, there only while the settings
// `assistant` and `assistant_usage_analysis` are both on; one button that waits while the
// plane asks and then shows the reading with its model and cost, or the plane's sentence.
// And Policy, which lists a purpose's switch only while `assistant` is on and says whether
// the deployment set a key.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { App } from "../src/App";
import { PEOPLE, button, freshBrowser, render, says, sees, signedInAs, startFake, visit, waitFor } from "./support";
import type { FakeDeployment } from "./support";

let fake: FakeDeployment;
let unmount: (() => void) | null = null;

beforeEach(async () => {
  freshBrowser();
  fake = await startFake();
});

afterEach(async () => {
  unmount?.();
  unmount = null;
  await fake.stop();
});

const card = (): HTMLElement | null => document.querySelector<HTMLElement>('section[aria-label="Ask the plane"]');

// The ask button, once it can be pressed.
const enabledAsk = (): HTMLButtonElement | null => {
  const ask = card() && button("Read this month's spend", card()!);
  return ask && !ask.disabled ? ask : null;
};

function switchOn(...keys: string[]): void {
  for (const key of keys) fake.admin.stored.set(key, true);
  fake.admin.stored.set("assistant_model", "gpt-5-mini");
}

async function overview(): Promise<void> {
  await signedInAs(fake, PEOPLE.alice);
  visit("#/overview");
  unmount = render(<App />).unmount;
  await waitFor(() => says("The fleet in one table"), "the overview");
}

describe("Ask the plane", () => {
  it("is not on Overview while the plane's model is off, or its purpose is", async () => {
    switchOn("assistant");
    await overview();
    expect(card()).toBeNull();
  });

  it("asks once, says it is asking, and shows the reading with its model and cost", async () => {
    switchOn("assistant", "assistant_usage_analysis");
    await overview();
    const ask = await waitFor(() => enabledAsk(), "the card's button, ready");

    fake.admin.holdMs = 300;
    ask.click();
    const waiting = await waitFor(() => button("Reading this month's spend…", card()!), "the button while the plane asks");
    expect(waiting.disabled).toBe(true);

    await sees("Most of this month's $412.50 went on the dev profile's large model", () => card());
    await sees("gpt-5-mini · under a cent", () => card());
    await waitFor(() => enabledAsk(), "the card's button, ready again");
  });

  it("shows the plane's sentence in place of a reading when the provider refuses", async () => {
    switchOn("assistant", "assistant_usage_analysis");
    fake.admin.assistantFailure = { class: "provider_refused", reason: "The model's provider refused the request. Check the key, the model and the address on Policy." };
    await overview();
    (await waitFor(() => card() && button("Read this month's spend", card()!), "the card's button")).click();

    await sees("The model's provider refused the request.", () => card());
    expect(card()!.querySelector('[role="alert"]')).not.toBeNull();
    expect(says("gpt-5-mini", card()!)).toBe(false);
  });

  it("is not on a team admin's Overview", async () => {
    switchOn("assistant", "assistant_usage_analysis");
    await signedInAs(fake, PEOPLE.bob);
    unmount = render(<App />).unmount;
    await waitFor(() => says("The fleet in one table"), "the overview, as the design team's admin");
    expect(card()).toBeNull();
  });
});

describe("the plane's model on Policy", () => {
  const section = (): HTMLElement | null => document.querySelector<HTMLElement>('section[aria-label="What the plane may ask a model"]');

  it("lists a purpose's switch only while assistant is on, and says whether a key is set", async () => {
    await signedInAs(fake, PEOPLE.alice);
    visit("#/policy");
    unmount = render(<App />).unmount;
    await waitFor(() => section(), "the plane's model's settings");
    expect(section()!.querySelector('[aria-label="assistant"]')).not.toBeNull();
    expect(section()!.querySelector('[aria-label="assistant_usage_analysis"]')).toBeNull();
    await sees("Key: set.", () => section());
    unmount();

    switchOn("assistant");
    fake.admin.stored.delete("assistant_model");
    fake.admin.assistantKeySet = false;
    unmount = render(<App />).unmount;
    await waitFor(() => section()?.querySelector('[aria-label="assistant_usage_analysis"]'), "the purpose's switch under assistant");
    await sees("Key: missing. Not configured", () => section());
    await sees("the model (assistant_model)", () => section());
  });
});
