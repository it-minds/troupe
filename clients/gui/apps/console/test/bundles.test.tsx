// Toolkits, the console's word for configuration bundles: the channels, a channel's page
// with what it holds now and its history folded (#1569), a version read whole, and
// publishing and retiring, against the fake plane's `admin.bundles.list`,
// `admin.bundle.get`, `.validate`, `.preview`, `.publish` and `.retire`, and the agent
// builder's `admin.agent.check` (#594).

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { PEOPLE, button, field, freshBrowser, link, opener, says, sees, seesButton, startFake, type, visit, waitFor } from "./support";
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

const heading = (): string => document.querySelector("h1")?.textContent ?? "";
const rowOf = (table: string, first: string): HTMLTableRowElement | null =>
  [...document.querySelectorAll<HTMLTableRowElement>(`table.${table} tbody tr`)].find((r) => (r.cells[0]?.textContent ?? "") === first) ?? null;
/** The channel page's history, folded until opened (#1569). */
const history = (): HTMLButtonElement | null => document.querySelector<HTMLButtonElement>("button.fold-summary");
/** The sheet open beside the page, or null. */
const sheet = (): HTMLElement | null => document.querySelector<HTMLElement>('[role="dialog"]');
/** A card on the channel page, by the name it carries. */
const card = (list: string, name: string): HTMLElement | null =>
  [...document.querySelectorAll<HTMLElement>(`[aria-label="${list}"] .card`)].find((c) => c.querySelector("b")?.textContent === name) ?? null;

const { open, close } = opener(() => fake);

const docsWriter = { name: "docs-writer", definition: "---\nmode: subagent\ndescription: Writes the docs a change needs.\n---\nYou write docs." };
const checklist = { name: "review-checklist", description: "How we review.", files: { "SKILL.md": "---\nname: review-checklist\n---\nRead the diff twice." } };

describe("the channels", () => {
  it("is Toolkits on the map, with the word's one definition on the entry and under the heading, and keeps its address", async () => {
    await open("#/bundles");
    const entry = await waitFor(() => link("Toolkits", document.querySelector("nav.rail")!), "the map's entry");
    expect(entry.getAttribute("href")).toBe("#/bundles");
    expect(entry.getAttribute("aria-current")).toBe("page");
    expect(entry.title).toBe("A toolkit: the agents, skills and MCP servers a profile's pods load, published on a channel as versions.");
    expect(heading()).toBe("Toolkits");
    expect(document.querySelector("p.lead")?.textContent).toContain(entry.title);
    expect(link("Configuration bundles", document.querySelector("nav.rail")!)).toBeNull();
    expect(says("Configuration bundle")).toBe(false);
  });

  it("lists each channel a profile follows, with its current version and the profiles on it", async () => {
    await open("#/bundles");
    await waitFor(() => rowOf("channels", "stable") && rowOf("channels", "canary"), "the channels");
    await sees("v2", () => rowOf("channels", "stable"));
    await sees("2 agents · 1 skill · 2 MCP servers", () => rowOf("channels", "stable"));
    await sees("dev, ux, build-box", () => rowOf("channels", "stable"));
    await sees("heavy", () => rowOf("channels", "canary"));
  });

  it("lists a channel's versions behind the fold, newest first, with the current one marked", async () => {
    await open("#/bundles/stable");
    (await waitFor(() => heading() === "stable" && history(), "stable's history")).click();
    await waitFor(() => rowOf("versions", "v2"), "the versions");
    await sees("current", () => rowOf("versions", "v2"));
    await sees("older", () => rowOf("versions", "v1"));
    await sees("dev, ux, build-box");
  });
});

describe("the organisation's channel (#1484)", () => {
  const underEveryProfile = async (): Promise<void> => {
    await fake.admin.call(PEOPLE.alice.subject, "admin.setting.put", { key: "organisation_channel", value: "canary" });
  };

  it("says every profile has it, in the list and on its page", async () => {
    await underEveryProfile();
    await open("#/bundles");
    await sees("Every profile", () => rowOf("channels", "canary"));
    await sees("dev, ux, build-box", () => rowOf("channels", "stable"));

    close();
    await open("#/bundles/canary");
    await waitFor(() => heading() === "canary" && says("Followed by Every profile"), "canary");
  });

  it("lists a skill's files that are not text with their size", async () => {
    const stable = fake.admin.bundles.get("stable")!;
    const current = stable.at(-1)!;
    const skills = (current.content["skills"] as Array<Record<string, unknown>>).map((s) => ({ ...s, assets: { "template.docx": btoa("x".repeat(2048)) } }));
    stable.push({ ...current, version: 3, hash: "sha256:assets0000", content: { ...current.content, skills } });

    await open("#/bundles/stable");
    await sees("template.docx (2 KiB)", () => rowOf("skills", "review-checklist"));
  });
});

describe("a channel's page (#1569)", () => {
  it("shows what the channel holds now: who follows it, its pods on the version, the agents, the servers with each tool a chip, and the skills", async () => {
    await open("#/bundles/stable");
    await waitFor(() => heading() === "stable" && says("Followed by dev, ux, build-box"), "stable");
    await sees("v2 · current");
    await sees("5 of 5 pods on v2");
    await sees("published 2026-10-09 14:20 UTC by alice@example.com");
    await sees("Reviews a pull request against the checklist.", () => card("Agents", "pr-reviewer"));
    await sees("subagent", () => card("Agents", "docs-writer"));
    const chips = await waitFor(() => {
      const found = [...document.querySelectorAll(`[aria-label="jira's tools"] .chip`)].map((c) => c.textContent);
      return found.length ? found : null;
    }, "jira's tools");
    expect(chips).toEqual(["search_issues", "get_issue"]);
    await sees("Its tools ask the person first.", () => card("MCP servers", "jira"));
    await sees("Tools it offers beyond this list are not known until listed.", () => card("MCP servers", "jira"));
    await sees("as the profile's own identity", () => card("MCP servers", "wiki"));
    await sees("Every tool it offers.", () => card("MCP servers", "wiki"));
    await sees("How we review.", () => rowOf("skills", "review-checklist"));
    await sees("pr-reviewer", () => rowOf("skills", "review-checklist"));
    await sees("SKILL.md, checklist.md", () => rowOf("skills", "review-checklist"));
    // The history is folded: its rows are not on the page until asked.
    expect(rowOf("versions", "v2")).toBeNull(); // at once: the page above is drawn, and the fold with it
    expect(says("sha256:5d1c0b7e")).toBe(false); // at once: the hash is a tooltip, not a line
    expect(history()!.textContent).toContain("History: 2 versions, each with what changed");
  });

  it("opens an agent's sheet from its card with the prompt, and the profile page's agent link lands on the sheet", async () => {
    await open("#/bundles/stable");
    (await waitFor(() => card("Agents", "pr-reviewer"), "the card")).click();
    const open1 = await waitFor(sheet, "the sheet");
    await sees("You review pull requests.", open1);
    await sees("Delegates to", open1);
    await sees("docs-writer", open1);
    await sees("None of its own: each tool keeps Troupe's own permission.", open1);
    await sees("core on dev: may run it", open1);
    await sees("1 session runs as it", open1);
    await sees("s-7f3a9c26", open1);
    button("Close", open1)!.click();
    await waitFor(() => sheet() === null, "the sheet closed");

    visit("#/bundles/stable/agent/docs-writer");
    const open2 = await waitFor(() => (sheet()?.textContent?.includes("docs-writer") ? sheet() : null), "the sheet on docs-writer");
    await sees("You write docs.", open2);
    await sees("Agent · from toolkit stable v2 · subagent", open2);
    button("Close", open2)!.click();
    await waitFor(() => sheet() === null && location.hash === "#/bundles/stable", "back on the channel");
  });

  it("lists what a server offers beyond the toolkit's list once a pod of a follower has asked it", async () => {
    await open("#/bundles/stable");
    (await waitFor(() => button("List its tools", card("MCP servers", "jira") ?? undefined), "jira's card")).click();
    await sees("Also offers 1 tool not listed: create_issue.", () => card("MCP servers", "jira"));
    expect(fake.admin.audit.some((a) => a.action === "mcp.call" && a.detail?.["server"] === "jira")).toBe(true);
  });

  it("says in one sentence what a follower's rules do to a server's tools", async () => {
    fake.admin.profiles.find((p) => p.name === "dev")!.spec!["permissions"] = { ask: ["mcp(jira.create_*)"], deny: ["mcp(jira.delete_issue)", "shell(curl)"] };
    await open("#/bundles/stable");
    await sees("dev refuses delete_issue, asks a person before create_*.", () => card("MCP servers", "jira"));
    expect(card("MCP servers", "wiki")!.textContent).not.toContain("dev refuses");
  });

  it("marks a skill with no description as a problem to fix, and says which agents may load it", async () => {
    await open("#/bundles/canary");
    await waitFor(() => heading() === "canary" && rowOf("skills", "release-notes"), "canary's skills");
    await sees("No description: add one to its entry", () => rowOf("skills", "release-notes"));
    await sees("every agent", () => rowOf("skills", "release-notes"));
    expect(rowOf("skills", "review-checklist")!.textContent).toContain("How we review.");
    await sees("as the person who runs the session", () => card("MCP servers", "calendar"));
  });

  it("folds the history, opens it with what each version changed, and keeps the older rows behind N more", async () => {
    const stable = fake.admin.bundles.get("stable")!;
    for (const version of [3, 4, 5]) stable.push({ ...stable[1]!, version, hash: `sha256:v${version}0000`, published_at: `2026-10-${10 + version}T10:00:00Z` });
    await open("#/bundles/stable");
    await waitFor(() => heading() === "stable" && says("v5 · current"), "stable on v5");
    expect(history()!.textContent).toContain("History: 5 versions");
    history()!.click();
    await waitFor(() => rowOf("versions", "v5") && rowOf("versions", "v3"), "the newest rows");
    expect(rowOf("versions", "v2")).toBeNull(); // at once: the rows above are drawn, and the older ones wait behind "2 more"
    await sees("nothing changed", () => rowOf("versions", "v3"));
    button("2 more")!.click();
    await waitFor(() => rowOf("versions", "v2") && rowOf("versions", "v1"), "the older rows");
    expect(button("2 more")).toBeNull(); // at once: the rows are drawn in the same render that takes the button away
    await sees("agents: pr-reviewer → pr-reviewer, docs-writer", () => rowOf("versions", "v2"));
    await sees("the first version", () => rowOf("versions", "v1"));
    expect(rowOf("versions", "v2")!.querySelector("a")!.title).toBe("Hash sha256:5d1c0b7e");
  });
});

describe("a version", () => {
  it("reads whole: its agents, skills and servers, which profiles use it, and what changed from the one before", async () => {
    await open("#/bundles/stable/2");
    await waitFor(() => heading() === "stable v2" && says("Which profiles use it"), "stable v2");
    await sees("Writes the docs a change needs.");
    await sees("SKILL.md, checklist.md");
    await sees("JIRA_TOKEN, from the Secret troupe-mcp-jira");
    await sees("search_issues, get_issue");
    const dev = rowOf("adoption", "dev")!;
    await sees("troupe-w-dev-0, troupe-w-dev-1", dev);
    await sees("What changed from v1");
    await sees("agents: pr-reviewer, docs-writer");
    await sees("mcp_servers: jira, wiki");
  });

  it("says what a pod behind the current version means for the sessions placed on it", async () => {
    // Every dev pod reports v2, so its page says nothing of the kind.
    await open("#/bundles/stable/2");
    await waitFor(() => heading() === "stable v2" && rowOf("adoption", "dev"), "stable v2");
    // at once: the adoption table is drawn by the render the wait saw, and the hint would stand beside it.
    expect(says("behind: the plane has told")).toBe(false);

    // A publish heavy's pod has not loaded: the version's page names the pod and the consequence.
    await fake.admin.call(PEOPLE.alice.subject, "admin.bundle.publish", { channel: "canary", content: { schema: 1, agents: [], skills: [], mcp_servers: [] } });
    await open("#/bundles/canary/2");
    await waitFor(() => heading() === "canary v2" && rowOf("adoption", "heavy"), "canary v2");
    await sees("troupe-w-heavy-0 (on sha256:c4a7e9d2)", () => rowOf("adoption", "heavy"));
    await sees("1 pod is behind: the plane has told it this version, and until it is loaded the sessions placed there are offered an older tool list.");
  });

  it("retires a version, previewed and shown as the audit recorded it", async () => {
    await open("#/bundles/stable/1");
    (await waitFor(() => button("Retire v1"), "v1")).click();
    await waitFor(() => says("Nothing new starts on v1; sessions already running on it are untouched."), "the preview");
    button("Retire v1")!.click();
    await waitFor(() => says("Recorded in the audit as bundle.retire on stable"), "the audit's note");
    expect(fake.admin.bundles.get("stable")![0]!.retired_at).not.toBeNull();
    await waitFor(() => says("retired"), "v1 read again");
  });

  it("publishes an older version's content again, as a new version", async () => {
    await open("#/bundles/stable/1");
    (await waitFor(() => button("Publish this content again"), "v1")).click();
    const source = await waitFor(() => field("Skills and MCP servers"), "the document");
    // The agents are the builder's; the rest of the document is as v1 had it.
    const { agents, ...rest } = fake.admin.bundles.get("stable")![0]!.content as Record<string, unknown>;
    expect(JSON.parse(source.value)).toEqual(rest);
    for (const a of agents as Array<{ name: string }>) await waitFor(() => rowOf("draft-agents", a.name), `${a.name} in the builder`);
    button("Check and preview")!.click();
    await waitFor(() => says("What will happen") && says("agents: pr-reviewer, docs-writer"), "the preview against v2");
    // Taking docs-writer away loses no team anything: nobody is allowed it.
    expect(says("Type stable to confirm")).toBe(false); // at once: the preview above is drawn, and its words with it
    button("Publish to stable")!.click();
    await waitFor(() => says("Recorded in the audit as bundle.publish on stable"), "the audit's note");
    expect(fake.admin.bundles.get("stable")!.map((b) => b.version)).toEqual([1, 2, 3]);
    expect(fake.admin.bundles.get("stable")!.at(-1)!.content).toEqual(fake.admin.bundles.get("stable")![0]!.content);
  });
});

/** The builder's form for one agent, once it is open. */
function builder(label: string): Promise<HTMLElement> {
  return waitFor(() => document.querySelector<HTMLElement>(`[role="group"][aria-label="${label}"]`), label);
}

describe("publishing", () => {
  it("previews who loses what, waits for the channel's name where a team loses something, and shows the record", async () => {
    await open("#/bundles/stable");
    (await waitFor(() => button("Publish a new version"), "stable")).click();
    const source = await waitFor(() => field("Skills and MCP servers"), "the document");
    (await waitFor(() => button("Remove pr-reviewer"), "pr-reviewer in the builder")).click();
    await waitFor(() => rowOf("draft-agents", "pr-reviewer") === null, "pr-reviewer taken out");
    type(source, JSON.stringify({ schema: 1, skills: [checklist], mcp_servers: [] }));
    button("Check and preview")!.click();
    await waitFor(() => says("core loses the agent pr-reviewer on dev: its grant allows an entry this version no longer has."), "who loses what");
    await sees("Every pod on dev, ux, build-box is told to update");
    expect((await seesButton("Publish to stable")).disabled).toBe(true);
    type(field("Type stable to confirm")!, "stable");
    await waitFor(() => !button("Publish to stable")!.disabled, "the name typed");
    button("Publish to stable")!.click();
    await waitFor(() => says("Recorded in the audit as bundle.publish on stable"), "the audit's note");
    const published = fake.admin.bundles.get("stable")!.at(-1)!;
    expect(published.version).toBe(3);
    expect(published.published_by).toBe("alice@example.com");
    expect((published.content["agents"] as Array<{ name: string }>).map((a) => a.name)).toEqual(["docs-writer"]);
    (await waitFor(() => (says("v3 · current") ? history() : null), "the page on v3")).click();
    await waitFor(() => rowOf("versions", "v3"), "v3 in the history");
  });

  it("builds an agent as fields, refused at its field in the daemon's words, and publishes the file it makes", async () => {
    await open("#/bundles/stable");
    (await waitFor(() => button("Publish a new version"), "stable")).click();
    (await waitFor(() => button("Add an agent"), "the builder")).click();
    const form = await builder("A new agent");
    type(field("Name", form)!, "triager");
    type(field("Description", form)!, "Sorts the incoming issues.");
    type(field("Tools", form)!, "read_file\nteleport");
    type(field("Instruction", form)!, "You sort the incoming issues by who should look at them.");
    await waitFor(() => form.querySelector('[aria-label="The definition"]')?.textContent?.includes("  - teleport"), "the file it makes");

    // Asked of the plane, which checks it by the daemon's rules and answers in its words.
    button("Check and add it", form)!.click();
    await waitFor(() => form.querySelector(".field-error")?.textContent?.startsWith("teleport is not a tool: the nearest are"), "the tool refused at Tools");
    expect(rowOf("draft-agents", "triager")).toBeNull();

    type(field("Tools", form)!, "read_file\ngrep");
    button("Check and add it", form)!.click();
    await waitFor(() => rowOf("draft-agents", "triager"), "triager in the draft");

    button("Check and preview")!.click();
    await waitFor(() => says("What will happen") && says("agents: pr-reviewer, docs-writer, triager"), "the preview");
    button("Publish to stable")!.click();
    await waitFor(() => says("Recorded in the audit as bundle.publish on stable"), "the audit's note");
    const published = fake.admin.bundles.get("stable")!.at(-1)!.content["agents"] as Array<{ name: string; definition: string }>;
    expect(published.find((a) => a.name === "triager")!.definition).toBe(
      "---\ndescription: Sorts the incoming issues.\nmode: primary\ntools:\n  - read_file\n  - grep\n---\nYou sort the incoming issues by who should look at them.",
    );
  });

  it("shows the plane's own sentences for a document it would refuse, and publishes nothing", async () => {
    await open("#/bundles/stable");
    (await waitFor(() => button("Publish a new version"), "stable")).click();
    const source = await waitFor(() => field("Skills and MCP servers"), "the document");
    {
      type(source, "{ not json");
      button("Check and preview")!.click();
      await waitFor(() => says("That is not JSON"), "the parse error");
      // An agent is not published as JSON any more: it is the builder's.
      type(source, JSON.stringify({ schema: 1, agents: [docsWriter], skills: [], mcp_servers: [] }));
      button("Check and preview")!.click();
      await waitFor(() => says("The agents are the builder's, above"), "agents refused in the JSON");
      // A name the daemon would refuse, at the name, in its words.
      (await waitFor(() => button("Add an agent"), "the builder")).click();
      const form = await builder("A new agent");
      type(field("Name", form)!, "Bad Name");
      button("Check and add it", form)!.click();
      await waitFor(() => form.querySelector(".field-error")?.textContent?.includes('"Bad Name" is not a name an agent may have'), "the name refused");
      button("Cancel the agent", form)!.click();
      type(source, JSON.stringify({ schema: 1, skills: [], mcp_servers: [{ name: "tools", url: "http://tools.example.com/mcp" }] }));
      button("Check and preview")!.click();
      await waitFor(() => says("mcp server tools: its url is https://"), "the plane's sentences");
    }
    // Read from the plane, which is what was asked: nothing was published, and nothing audited as one.
    expect(fake.admin.bundles.get("stable")!.length).toBe(2);
    expect(fake.admin.audit.some((a) => a.action === "bundle.publish")).toBe(false);
  });

  it("takes the toolkit author's about in the document, its refusal in the plane's words and its change in the preview", async () => {
    await open("#/bundles/stable");
    (await waitFor(() => button("Publish a new version"), "stable")).click();
    const source = await waitFor(() => field("Skills and MCP servers"), "the document");
    const rest = JSON.parse(source.value) as { mcp_servers: Array<Record<string, unknown>> };
    const withAbout = (tools: Record<string, string>): string =>
      JSON.stringify({
        ...rest,
        about: { summary: "Builds and reviews the team's services." },
        mcp_servers: rest.mcp_servers.map((s) => (s["name"] === "jira" ? { ...s, about: { summary: "The team's issue tracker", tools } } : s)),
      });

    // A line for a tool jira's allowlist does not carry is refused, by the server and the name.
    type(source, withAbout({ delete_issue: "Deletes one issue" }));
    button("Check and preview")!.click();
    await waitFor(() => says("mcp server jira: about.tools names delete_issue, which its tools do not carry"), "the plane's sentence");

    type(source, withAbout({ get_issue: "Reads one issue" }));
    button("Check and preview")!.click();
    await waitFor(() => says("What will happen"), "the preview");
    // A change to about is a line of the diff as any other field's is.
    const diff = document.querySelector(".diff")!.textContent;
    expect(diff).toContain(`+ about: {"summary":"Builds and reviews the team's services."}`);
    expect(diff).toContain(`+ mcp_servers.jira.about: {"summary":"The team's issue tracker","tools":{"get_issue":"Reads one issue"}}`);
  });

  it("opens a channel nothing follows yet, and publishes its first version", async () => {
    await open("#/bundles");
    const another = await waitFor(() => document.querySelector<HTMLFormElement>('form[aria-label="Another channel"]'), "the channels");
    expect([...document.querySelectorAll("h2.screen")].some((h) => h.textContent === "Another channel")).toBe(true); // at once: the heading is drawn with the form
    type(field("Channel", another)!, "nightly");
    button("Open", another)!.click();
    await waitFor(() => heading() === "nightly" && says("Nothing published on this channel"), "the empty channel");
    button("Publish the first version")!.click();
    (await waitFor(() => button("Add an agent"), "the builder")).click();
    const form = await builder("A new agent");
    type(field("Name", form)!, "docs-writer");
    type(field("Mode", form)!, "subagent");
    type(field("Description", form)!, "Writes the docs a change needs.");
    type(field("Instruction", form)!, "You write docs.");
    button("Check and add it", form)!.click();
    await waitFor(() => rowOf("draft-agents", "docs-writer"), "docs-writer in the draft");
    button("Check and preview")!.click();
    await waitFor(() => says("No profile follows nightly yet"), "the preview");
    button("Publish to nightly")!.click();
    await waitFor(() => says("Recorded in the audit as bundle.publish on nightly"), "the audit's note");
    expect(fake.admin.bundles.get("nightly")!.length).toBe(1);
    expect((fake.admin.bundles.get("nightly")![0]!.content["agents"] as Array<{ definition: string }>)[0]!.definition).toContain("mode: subagent");
  });
});

describe("the builder, profile first (#594)", () => {
  const profileRow = (agent: string): HTMLElement | null => document.querySelector<HTMLElement>(`article.agent-card[aria-label="${agent}"]`);

  it("lists a profile's agents from its toolkit in effect, and opens the builder on one with the fields it lacked", async () => {
    await open("#/profiles/dev/agents");
    await waitFor(() => profileRow("pr-reviewer") && profileRow("docs-writer"), "dev's agents");
    await sees("delegates to docs-writer", () => profileRow("pr-reviewer"));
    // core's grant allows pr-reviewer alone: the rest are narrowed away for it.
    expect(profileRow("pr-reviewer")!.textContent).toContain("core");
    expect(profileRow("docs-writer")!.textContent).toContain("not core: a grant narrows it");
    // Troupe's own primaries, which dev offers since its toolkit has neither, are copied, not edited.
    expect(profileRow("build")!.textContent).toContain("Shipped with Troupe");
    await waitFor(() => link("Copy build into stable", profileRow("build")!), "the copy offered for build");

    link("Open pr-reviewer in the builder", profileRow("pr-reviewer")!)!.click();
    // The link lands on the agent's sheet (#1569), and the builder opens from there.
    (await waitFor(() => button("Edit pr-reviewer in the builder", sheet() ?? undefined), "the sheet on pr-reviewer")).click();
    const form = await builder("Edit pr-reviewer");
    await sees("core on dev: may run it", form);
    await sees("It may delegate to docs-writer.", form);

    // The model is picked from the ones the plane knows dev's provider by.
    const model = await waitFor(() => (field("Model", form) instanceof HTMLSelectElement ? (field("Model", form) as HTMLSelectElement) : null), "the model picker");
    expect([...model.options].map((o) => o.textContent)).toContain("glm-5.2: the profile's model");
    type(model, "glm-5.2");
    button("Add a permission", form)!.click();
    type(await waitFor(() => form.querySelector<HTMLInputElement>('[aria-label="Permission 1 tool"]'), "a permission row"), "shell");
    type(await waitFor(() => form.querySelector<HTMLSelectElement>('[aria-label="Permission for shell"]'), "its permission"), "deny");
    type(field("Max turns", form)!, "30");
    const skill = await waitFor(() => [...form.querySelectorAll<HTMLLabelElement>('[aria-label="Skills"] label')].find((l) => l.textContent?.includes("review-checklist"))?.querySelector("input"), "the toolkit's skill");
    skill.click();
    await waitFor(() => form.querySelector('[aria-label="The definition"]')?.textContent?.includes("max_turns: 30"), "the file it makes");

    button("Check and keep pr-reviewer", form)!.click();
    await waitFor(() => !document.querySelector('[role="group"][aria-label="Edit pr-reviewer"]'), "kept");
    button("Check and preview")!.click();
    // The names did not change; the plane's diff says each field of the file that did.
    await waitFor(() => says("What will happen") && says("agents.pr-reviewer.model: glm-5.2"), "the preview naming the changed field");
    await sees("agents.pr-reviewer.max_turns: 30");
    expect(says("agents: ")).toBe(false);
    (await waitFor(() => button("Publish to stable"), "the preview")).click();
    await waitFor(() => says("Recorded in the audit as bundle.publish on stable"), "the audit's note");
    const published = (fake.admin.bundles.get("stable")!.at(-1)!.content["agents"] as Array<{ name: string; definition: string }>).find((a) => a.name === "pr-reviewer")!;
    expect(published.definition).toBe(
      "---\nmode: primary\ndescription: Reviews a pull request against the checklist.\nmodel: glm-5.2\npermissions:\n  shell: deny\nmax_turns: 30\nskills:\n  - review-checklist\n---\nYou review pull requests.",
    );
  });

  it("copies a built-in into the profile's channel as a new agent, and makes a subagent ask before it is delegated to", async () => {
    await open("#/profiles/dev/agents");
    link("Copy build into stable", await waitFor(() => profileRow("build"), "dev's agents"))!.click();
    // The link lands on the built-in's sheet (#1569), which says it is not the toolkit's and offers the copy.
    const shipped = await waitFor(() => (sheet()?.textContent?.includes("shipped with Troupe") ? sheet() : null), "the sheet on build");
    await sees("You are the build agent.", shipped);
    button("Copy build into stable", shipped)!.click();
    const form = await builder("A copy of build");
    await sees("from build, shipped with Troupe", form);
    expect(form.querySelector('[aria-label="The definition"]')!.textContent).toContain("You are the build agent.");
    type(field("Name", form)!, "builder");
    button("Check and add it", form)!.click();
    await waitFor(() => rowOf("draft-agents", "builder"), "the copy in the draft");

    // A subagent of the draft, made to ask the person first.
    button("Edit docs-writer")!.click();
    const sub = await builder("Edit docs-writer");
    await sees("Called by pr-reviewer, builder", sub);
    type(field("Delegation", sub)!, "ask");
    button("Check and keep docs-writer", sub)!.click();
    await sees("asks the person first", () => rowOf("draft-agents", "docs-writer"));

    // And Copy from the editor itself: a published agent, under a new name.
    button("Copy an agent")!.click();
    type(await waitFor(() => field("Copy from"), "the sources"), "published:stable:pr-reviewer");
    button("Copy it")!.click();
    const copy = await builder("A copy of pr-reviewer");
    type(field("Name", copy)!, "second-reviewer");
    button("Check and add it", copy)!.click();
    await waitFor(() => rowOf("draft-agents", "second-reviewer"), "the second copy in the draft");

    button("Check and preview")!.click();
    (await waitFor(() => button("Publish to stable"), "the preview")).click();
    await waitFor(() => says("Recorded in the audit as bundle.publish on stable"), "the audit's note");
    const agents = fake.admin.bundles.get("stable")!.at(-1)!.content["agents"] as Array<{ name: string; definition: string }>;
    expect(agents.map((a) => a.name)).toEqual(["pr-reviewer", "docs-writer", "builder", "second-reviewer"]);
    expect(agents.find((a) => a.name === "docs-writer")!.definition).toContain("\ndelegation: ask\n");
  });
});

describe("a plane in gitops mode", () => {
  const source = "https://git.example.com/platform/troupe.git";

  beforeEach(() => {
    fake.admin.mode = "gitops";
    fake.admin.gitopsSource = source;
    fake.admin.bundleResources.set("stable", { held: true, generation: 4, version: 2, revision: "4f2a9c1" });
    fake.admin.bundleResources.set("drafts", { held: false, generation: null, version: null, problem: "refused", problem_generation: 1, reasons: ["agent Bad: a name is lowercase letters, digits and dashes"] });
  });

  it("marks the channel a repository holds, the one it refused, and leaves the rest as they are", async () => {
    await open("#/bundles");
    await waitFor(() => rowOf("channels", "stable") && rowOf("channels", "drafts"), "the channels");
    await sees("held", () => rowOf("channels", "stable"));
    await sees("refused, not held", () => rowOf("channels", "drafts"));
    await sees("nothing published", () => rowOf("channels", "drafts"));
    expect(rowOf("channels", "canary")!.textContent).not.toContain("held");
  });

  it("locks a held channel: what the pass last read, no publish, and retiring still offered", async () => {
    await open("#/bundles/stable");
    await waitFor(() => heading() === "stable" && says("Held in a repository"), "stable, held");
    await sees("channel's toolkit is a resource a repository holds");
    await sees(source);
    await sees("To go back, revert the commit: the old content is published as a new version.");
    await sees("Last read: generation 4, published as v2 (revision 4f2a9c1, as the resource says).");
    // The state line says which commit published it, and an agent's sheet opens the repository.
    await sees("published 2026-10-09 14:20 UTC from commit 4f2a9c1");
    expect(button("Publish a new version")).toBeNull();
    (await waitFor(() => card("Agents", "pr-reviewer"), "the card")).click();
    const open1 = await waitFor(sheet, "the sheet");
    expect((await waitFor(() => link("Open in repository", open1), "the repository link")).href).toBe(source);
    expect(button("Edit pr-reviewer in the builder", open1)).toBeNull(); // at once: the link above is drawn in the same render
    button("Close", open1)!.click();
    (await waitFor(() => (sheet() === null ? history() : null), "the history")).click();
    await waitFor(() => rowOf("versions", "v2"), "the versions");

    visit("#/bundles/stable/1");
    await waitFor(() => heading() === "stable v1" && says("Which profiles use it"), "v1");
    expect(button("Publish this content again")).toBeNull();
    (await waitFor(() => button("Retire v1"), "retire offered")).click();
    await waitFor(() => says("the repository's pass does not publish it again"), "the retire preview");
  });

  it("names the ConfigMaps a version was read from", async () => {
    fake.admin.bundleResources.set("stable", {
      held: true,
      generation: 4,
      version: 2,
      configmaps: [
        { name: "skill-review", resource_version: "812" },
        { name: "skill-release", resource_version: "815" },
      ],
    });
    await open("#/bundles/stable");
    await waitFor(() => heading() === "stable" && says("Held in a repository"), "stable, held");
    await sees("Read from ConfigMaps skill-review (resource version 812), skill-release (resource version 815): the resource's own file does not have this version's hash.");
  });

  it("says why a resource that holds nothing was refused, and still publishes by hand", async () => {
    await open("#/bundles/drafts");
    await waitFor(() => heading() === "drafts" && says("The plane refused the resource"), "drafts, refused");
    await sees("a name is lowercase letters, digits and dashes");
    expect(says("Held in a repository")).toBe(false);
    await waitFor(() => button("Publish the first version"), "the publish offered");
  });

  it("a held version retired is said, with nothing published again", async () => {
    fake.admin.bundleResources.set("stable", { held: true, generation: 4, version: 2, problem: "retired", reasons: ["v2, the repository's content, is retired: new sessions get v1; commit a change to publish again"] });
    await open("#/bundles/stable");
    await waitFor(() => heading() === "stable" && says("has been retired"), "stable, retired");
    await sees("commit a change to publish again");
  });

  it("an unheld channel publishes as on a direct plane", async () => {
    await open("#/bundles/canary");
    await waitFor(() => heading() === "canary" && button("Publish a new version"), "canary");
    expect(says("Held in a repository")).toBe(false);
  });
});

describe("a team admin", () => {
  it("reads the channels their teams' profiles follow, and is offered no publish or retire", async () => {
    await open("#/bundles", PEOPLE.bob);
    await waitFor(() => rowOf("channels", "stable"), "the channels");
    expect(rowOf("channels", "canary")).toBeNull();
    await sees("ux", () => rowOf("channels", "stable"));

    link("stable", rowOf("channels", "stable")!)!.click();
    await waitFor(() => heading() === "stable" && says("Followed by ux"), "stable");
    expect(button("Publish a new version")).toBeNull();
    // What the plane does not answer a team admin is not asked for: no rules, no listing of a server's tools.
    await sees("Tools it offers beyond this list are not known until a pod lists them.", () => card("MCP servers", "jira"));
    expect(button("List its tools")).toBeNull(); // at once: the card above is drawn whole
    (await waitFor(() => card("Agents", "pr-reviewer"), "the card")).click();
    const open1 = await waitFor(sheet, "the sheet");
    await sees("You review pull requests.", open1);
    expect(button("Edit pr-reviewer in the builder", open1)).toBeNull(); // at once: the prompt above is drawn in the same render
    button("Close", open1)!.click();
    (await waitFor(() => (sheet() === null ? history() : null), "the history")).click();
    await waitFor(() => rowOf("versions", "v2"), "the versions");

    visit("#/bundles/stable/2");
    await waitFor(() => heading() === "stable v2" && says("Which profiles use it"), "v2");
    expect(button("Retire v2")).toBeNull();
    expect(button("Publish this content again")).toBeNull();
    expect(link("dev", rowOf("adoption", "dev")!)).toBeNull();
  });
});
