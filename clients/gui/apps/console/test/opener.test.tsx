// The helper that opens the console for a test: opening it again leaves one console in the
// page, not two. A first one left mounted keeps reading the plane the test then stops, and
// its error and its buttons are what the next test finds in the page.

import { afterEach, beforeEach, expect, it } from "vitest";
import { PEOPLE, freshBrowser, opener, sees, startFake } from "./support";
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

it("leaves one console in the page when a test opens it twice", async () => {
  await open("#/profiles");
  await sees("Profiles");
  await open("#/profiles", PEOPLE.bob);
  await sees("Profiles");
  expect(document.body.children.length).toBe(1);
});
