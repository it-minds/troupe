// Notification channels on Integrations (troupe #1346): a webhook channel made with a
// preset, previewed with a sample before it is saved, its signing key shown once, a test
// sent to it, a template that breaks the rule refused with the line that says where, a
// gone channel cleared by a new URL, removal typed by its name, and a team admin's own
// team's channels alone, against the fake plane's `admin.notification.*`.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { PEOPLE, button, field, freshBrowser, opener, says, sees, sleep, startFake, type, waitFor } from "./support";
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

const card = (): HTMLElement => document.querySelector<HTMLElement>('[aria-label="Notification channels"]')!;
const row = (name: string): HTMLElement | null => document.querySelector<HTMLElement>(`[aria-label="The channel ${name}"]`);

describe("notification channels", () => {
  it("lists each channel by its host alone, its shape, its default and its key's version", async () => {
    await open("#/integrations");
    const core = await waitFor(() => row("core-teams"), "the core team's channel");
    await sees("the team core", core);
    await sees("example.webhook.office.com", core);
    await sees("Microsoft Teams (Workflows)", core);
    await sees("is not told on it", core);
    await sees("version 1", core);
    expect(says("/workflows/core", card())).toBe(false); // at once: the row is drawn, and the URL's path is in no answer
  });

  it("makes one with the teams preset, previewed with a sample, its key shown once, and tests it", async () => {
    await open("#/integrations");
    (await waitFor(() => button("New channel", card()), "the channels")).click();
    type(await waitFor(() => field("Name", card()), "the form"), "design-teams");
    type(field("URL", card())!, "https://example.webhook.office.com/workflows/design");
    type(field("For", card())!, "design");
    type(field("Shape", card())!, "teams");
    button("Preview with a sample", card())!.click();
    await waitFor(() => says("AdaptiveCard", card()) && says("waiting for an answer", card()), "the sample filled");

    button("Preview the change", card())!.click();
    await waitFor(() => says("What will happen") && says("The channel is made with a signing key, shown once, here."), "the preview");
    button("Make it")!.click();
    await waitFor(() => says("design-teams's signing key"), "the key shown once");
    await sees("whsec_");
    expect(fake.admin.audit.some((a) => a.action === "notification.channel.put" && a.subject_id === "design-teams")).toBe(true);
    expect(JSON.stringify(fake.admin.audit)).not.toContain("/workflows/design");
    button("I have copied it")!.click();

    const made = await waitFor(() => row("design-teams"), "the new channel");
    button("Send a test", made)!.click();
    await sees("design-teams took the sample, signed, naming you.", made);
    expect(fake.admin.channels.posted.at(-1)?.channel).toBe("design-teams");
  });

  it("refuses a template that breaks the rule, with the line that says which placeholder", async () => {
    await open("#/integrations");
    (await waitFor(() => button("New channel", card()), "the channels")).click();
    type(await waitFor(() => field("Shape", card()), "the form"), "slack");
    button("Copy into a template", card())!.click();
    const template = await waitFor(() => field("Template", card()), "the template copied");
    expect(template.value).toContain('"blocks"');
    type(template, '{\n  "text": "{{title}}",\n  "count": {{event}}\n}');
    button("Preview with a sample", card())!.click();
    await waitFor(() => says("{{event}} on line 3 stands outside a JSON string", card()), "the refusal");
  });

  it("shows a gone channel, which a new URL clears", async () => {
    await open("#/integrations");
    const gone = await waitFor(() => row("everyone-chat"), "the gone channel");
    await sees("Gone", gone);
    await sees("chat.example.com answered 410", gone);
    expect(button("Send a test", gone)!.disabled).toBe(true); // at once: the row is drawn with its buttons

    button("Change", gone)!.click();
    type(await waitFor(() => field("URL", card()), "the form"), "https://chat.example.com/hooks/new");
    button("Preview the change", card())!.click();
    await waitFor(() => says("Every post goes to the new URL"), "the preview");
    button("Save")!.click();
    await waitFor(() => says("Recorded in the audit as notification.channel.put on everyone-chat"), "the audit's note");
    await waitFor(() => row("everyone-chat") && says("posting", row("everyone-chat")!), "the channel posting again");
    expect(fake.admin.channels.get("everyone-chat")?.state).toBe("ok");
  });

  it("rotates a key behind a preview and removes a channel once its name is typed", async () => {
    await open("#/integrations");
    const core = await waitFor(() => row("core-teams"), "the core team's channel");
    button("Rotate the key", core)!.click();
    await waitFor(() => says("a new key, shown once"), "the preview");
    button("Rotate the key", document.querySelector<HTMLElement>(".preview")!)!.click();
    await waitFor(() => says("core-teams's signing key"), "the new key");
    button("I have copied it")!.click();
    await waitFor(() => row("core-teams") && says("version 2", row("core-teams")!), "the key's version");

    button("Remove", row("core-teams")!)!.click();
    type(await waitFor(() => field("Type core-teams to confirm"), "the typed confirmation"), "core-teams");
    await waitFor(() => !button("Remove it")!.disabled, "the name typed");
    button("Remove it")!.click();
    await waitFor(() => row("core-teams") === null, "the channel removed");
    expect(fake.admin.channels.get("core-teams")).toBeUndefined();
  });

  it("says, while chat channels are off, that nothing is posted until they are on, and links the setting (troupe #1455)", async () => {
    await open("#/integrations");
    await waitFor(() => row("core-teams"), "the channels");
    const note = await waitFor(() => card().querySelector<HTMLElement>("p.chat-off"), "the note that chat channels are off");
    await sees("Nothing is posted to any channel here until Chat channels is on", note);
    await sees("the part people choose from is being redesigned", note);
    expect(note.querySelector("a")?.getAttribute("href")).toBe("#/policy");
    close();

    fake.admin.stored.set("chat_channels", true);
    await open("#/integrations");
    await waitFor(() => row("core-teams"), "the channels");
    await sleep(50);
    expect(card().querySelector("p.chat-off")).toBeNull();
  });

  it("is a team admin's for their teams alone", async () => {
    await open("#/integrations", PEOPLE.bob);
    await waitFor(() => says("Notification channels"), "the channels");
    await waitFor(() => says("No notification channels yet", card()), "none of design's");
    expect(row("core-teams")).toBeNull();
    (await waitFor(() => button("New channel", card()), "the button")).click();
    const team = await waitFor(() => field("For", card()) as HTMLSelectElement | null, "the form");
    expect([...team.options].map((o) => o.value)).toEqual(["design"]);
  });
});

describe("a channel that accepts content", () => {
  it("is marked with both switches, and saves both", async () => {
    await open("#/integrations");
    const core = await waitFor(() => row("core-teams"), "the core team's channel");
    await sees("Agents may post", core);
    button("Change", core)!.click();
    type(await waitFor(() => field("Accepts content", core), "the form"), "on");
    type(await waitFor(() => field("Also from sensitive sessions", core), "the second switch"), "on");
    button("Preview the change", core)!.click();
    await waitFor(() => says("accepts_sensitive"), "the change's lines");
    button("Save")!.click();
    await sees("yes, sensitive sessions too", core);
    expect(fake.admin.channels.get("core-teams")).toMatchObject({ accepts_content: true, accepts_sensitive: true });
  });

  it("offers the second switch only with the first", async () => {
    await open("#/integrations");
    const core = await waitFor(() => row("core-teams"), "the core team's channel");
    button("Change", core)!.click();
    const first = await waitFor(() => field("Accepts content", core), "the form");
    expect(field("Also from sensitive sessions", core)).toBeNull(); // at once: the form is drawn whole
    type(first, "on");
    await waitFor(() => field("Also from sensitive sessions", core), "the second switch");
    type(first, "off");
    await waitFor(() => field("Also from sensitive sessions", core) === null, "the second switch gone");
  });
});
