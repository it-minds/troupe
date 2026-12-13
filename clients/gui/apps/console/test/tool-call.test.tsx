// Call a tool, on a profile's page (troupe #1378): a platform admin picks one of the servers
// the profile's pods load, lists its tools, fills the arguments in a form built from the
// tool's input schema and calls it as the profile, against the fake plane's stepped
// `admin.mcp.call`. Four steps and the raw result; a failing step stops the list; a person
// server is explained; a tool not marked read-only waits for its name to be typed; a profile
// with no pod up says so.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { aboutTool, argumentsOf, fieldsOf } from "../src/views/ToolCall";
import { freshBrowser, opener, sees, seesButton, seesEnabled, seesField, startFake, type, waitFor } from "./support";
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

const section = (): HTMLElement | null => document.querySelector<HTMLElement>('section[aria-label="Call a tool"]');
// Each step's head, as its status says it: the step and its outcome, the glyph left out.
const heads = (): string[] =>
  [...document.querySelectorAll('ol[aria-label="Each step of the call"] > li > .status')].map((st) => (st.textContent ?? "").replace(/^\S+\s+/, ""));
const steps = (): string[] => [...document.querySelectorAll('ol[aria-label="Each step of the call"] > li')].map((li) => li.textContent ?? "");

async function listTools(profile: string, server: string): Promise<void> {
  await open(`#/profiles/${profile}/access`);
  type(await seesField("Server", (await waitFor(section, "Call a tool"))!), server);
  (await seesEnabled(`List ${server}'s tools`)).click();
  await seesField("Tool");
}

describe("calling a profile's tool as the profile", () => {
  it("calls a read-only tool with the arguments its schema asks for, and shows the four steps and the result", async () => {
    await listTools("dev", "jira");
    await sees("kept nowhere");
    type(await seesField("Tool"), "search_issues");
    type(await seesField("query"), "project = OPS");
    type(await seesField("limit"), "5");
    const sent: Array<Record<string, unknown>> = [];
    const call = fake.admin.call.bind(fake.admin);
    fake.admin.call = (subject, method, params) => {
      if (method === "admin.mcp.call") sent.push(params);
      return call(subject, method, params);
    };
    (await seesEnabled("Call search_issues")).click();
    await sees("3 issues match project = OPS");
    expect(heads()).toEqual([
      "The credential · ok",
      "The connection · ok",
      "Discovery (tools/list) · ok",
      "The call (tools/call) · ok",
    ]);
    await sees("The cluster's egress policy lets a pod reach mcp.example.com.");
    expect(sent).toEqual([{ profile: "dev", server: "jira", tool: "search_issues", arguments: { query: "project = OPS", limit: 5 } }]);
    const row = fake.admin.audit.at(-1)!;
    expect([row.action, row.subject_id, row.detail]).toEqual(["mcp.call", "dev", { server: "jira", tool: "search_issues", outcome: "ok", stopped_at: null, pod: "troupe-w-dev-0" }]);
  });

  it("stops the list at the step that failed and says why", async () => {
    await open("#/profiles/dev/access");
    type(await seesField("Server", (await waitFor(section, "Call a tool"))!), "wiki");
    (await seesEnabled("List wiki's tools")).click();
    await sees("It stopped at the credential.");
    await sees("401: invalid_client");
    expect(steps()).toHaveLength(1);
  });

  it("waits for a tool not marked read-only to be typed, then calls it", async () => {
    await listTools("heavy", "tracker");
    type(await seesField("Tool"), "create_ticket");
    await sees("does not mark create_ticket read-only");
    type(await seesField("title"), "Disk full");
    expect((await seesButton("Call create_ticket")).disabled).toBe(true);
    type(await seesField("Type create_ticket to call it"), "create_ticket");
    (await seesEnabled("Call create_ticket")).click();
    await sees("opened ticket T-301: Disk full");
  });

  it("refuses a value that is not its field's type before anything is sent", async () => {
    await listTools("dev", "jira");
    type(await seesField("Tool"), "search_issues");
    type(await seesField("query"), "x");
    type(await seesField("limit"), "many");
    await sees("limit is a whole number");
    expect((await seesButton("Call search_issues")).disabled).toBe(true);
  });

  it("explains a server called as the person who runs the session", async () => {
    await open("#/profiles/heavy/access");
    type(await seesField("Server", (await waitFor(section, "Call a tool"))!), "calendar");
    (await seesEnabled("List calendar's tools")).click();
    await sees("is called as the person who runs the session, so it is not called from here");
    await sees("the plane holds nobody's");
  });

  it("lists each tool by its name alone, what the server says of it on hover (troupe #1381)", async () => {
    await listTools("heavy", "tracker");
    const options = [...(await seesField("Tool")).querySelectorAll("option")].filter((o) => o.value !== "");
    expect(options.map((o) => o.textContent)).toEqual(["whoami", "create_ticket"]);
    expect(options.map((o) => o.title)).toEqual(["Who am I", "Create a ticket Not marked read-only."]);
    expect(section()!.textContent).not.toContain("Opens a ticket");
  });

  it("says when no pod of the profile is up", async () => {
    await open("#/profiles/build-box/access");
    await waitFor(section, "Call a tool");
    (await seesEnabled("List jira's tools")).click();
    await sees("No pod to call from");
    await sees("no pod of build-box is up");
  });
});

describe("the argument form", () => {
  const schema = { type: "object", properties: { q: { type: "string" }, n: { type: "integer" }, on: { type: "boolean" }, tags: { type: "array" } }, required: ["q"] };

  it("is built from the schema, required fields marked", () => {
    expect(fieldsOf(schema).map((f) => [f.name, f.type, f.required])).toEqual([
      ["q", "string", true],
      ["n", "integer", false],
      ["on", "boolean", false],
      ["tags", "array", false],
    ]);
  });

  it("says of a tool on hover its title, else its summary, then its standing", () => {
    expect(aboutTool({ title: "Who am I", summary: "Says who.", read_only: true, allowed: true })).toBe("Who am I");
    expect(aboutTool({ title: null, summary: "Says who.", read_only: false, allowed: false })).toBe("Says who. Not marked read-only. The toolkit leaves it out.");
    expect(aboutTool({ title: null, summary: null, read_only: true, allowed: true })).toBeUndefined();
  });

  it("makes the arguments of their types, leaving out what is empty", () => {
    expect(argumentsOf(schema, { q: "a", n: "2", on: "false", tags: '["x"]' })).toEqual({ arguments: { q: "a", n: 2, on: false, tags: ["x"] } });
    expect(argumentsOf(schema, { q: "a" })).toEqual({ arguments: { q: "a" } });
    expect(argumentsOf(schema, {})).toEqual({ field: "q", problem: "q is required" });
    expect(argumentsOf(schema, { q: "a", n: "1.5" })).toEqual({ field: "n", problem: "n is a whole number" });
    expect(argumentsOf(schema, { q: "a", tags: "[" })).toEqual({ field: "tags", problem: "tags is JSON" });
  });
});
