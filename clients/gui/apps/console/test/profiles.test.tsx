// Profiles: the list, a profile read whole, and the editor, against the fake plane's
// `admin.profiles.list`, `admin.profile.get`, `.preview`, `.put` and `.delete`. The editor
// is held to the rule the plane's own editor is: it writes the paths it has fields for and
// carries every other part of the spec through a save as it was loaded.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { budgetMicros, draftOf, keptOf, llmWithoutEndpoint } from "../src/views/Profiles";
import { PEOPLE, button, field, freshBrowser, link, opener, opens, recordCalls, says, sees, seesButton, seesEnabled, seesField, startFake, type, visit, waitFor } from "./support";
import { PROVIDER_TYPES } from "../../../packages/client/test/support/provider-types.js";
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
const row = (name: string): HTMLTableRowElement | null =>
  [...document.querySelectorAll<HTMLTableRowElement>("table.profiles tbody tr")].find((r) => (r.cells[0]?.textContent ?? "") === name) ?? null;

const { open, close } = opener(() => fake);

describe("the profile list", () => {
  it("lists every profile with its state, its pods, its image and the teams it is granted to", async () => {
    await open("#/profiles");
    await waitFor(() => row("dev") && row("build-box"), "the profiles");
    await sees("draining", () => row("dev"));
    await sees("2 / 2", () => row("dev"));
    await sees("registry.example.com/troupe/worker:0.17.0-beta", () => row("dev"));
    await sees("core", () => row("dev"));
    await sees("core, design", () => row("ux"));
    await sees("degraded", () => row("heavy"));
    await sees("none", () => row("heavy"));
    await sees("unknown", () => row("build-box"));
    expect(link("dev", row("dev")!)!.getAttribute("href")).toBe("#/profiles/dev");
    await seesButton("New profile");
  });

  it("shows a team admin the profiles their teams are granted, and no profile's page or editor", async () => {
    await open("#/profiles", PEOPLE.bob);
    await waitFor(() => row("ux"), "design's profiles");
    expect(row("dev")).toBeNull();
    expect(link("ux", row("ux")!)).toBeNull();
    await sees("A profile's settings are a platform admin's");
    expect(button("New profile")).toBeNull();

    visit("#/profiles/ux");
    await waitFor(() => heading() === "Profiles" && row("ux"), "the list, not the page");
    expect(button("Change ux")).toBeNull();
  });
});

describe("a profile", () => {
  it("reads every field of its spec, those the editor has no field for and those it has never heard of included", async () => {
    await open("#/profiles/dev");
    await waitFor(() => heading() === "dev" && says("Who may use it"), "dev");
    await sees("granted to core");
    // The model and what runs it, on Runtime; the fields the editor writes among them.
    visit("#/profiles/dev/runtime");
    await sees("https://llm-gw.example.com/v1");
    await sees("qwen3.6-35b");
    await sees("llm-gateway · api-key");
    await sees("fast-ssd");
    await sees("glm-5.2: 0.5 in, 1.5 out");
    await sees("v2, on every pod");
    await sees("troupe-w-dev-1");
    // One no section reads, as it is; and what the plane writes, apart: each behind a fold.
    await opens("Everything else in its spec");
    await sees("sandboxHints.tmpfs");
    await opens("Written by the plane");
    await sees("sessionsPerPod");
    // The reach, GitHub, a server's credential settings and the identities, on Access.
    visit("#/profiles/dev/access");
    await sees("llm-gw.example.com, mcp.example.com");
    await sees("contents: write, pull_requests: write, checks: read");
    await opens("Its own servers' settings");
    await sees("credentialMode: profile");
    await sees('secretRef: {"name":"jira-mcp","key":"token"}');
    await opens("Who it is at MCP servers");
    await sees("troupe-dev");
    // A subject of the identity's own, the assertion's iss and sub, beside its client.
    await sees("troupe-dev · as sys-dev");
    await sees("wiki.read");
  });

  it("answers the first questions in six tiles, each saying where its answer came from, and the chain it runs on", async () => {
    await open("#/profiles/dev");
    await waitFor(() => heading() === "dev" && says("Who may use it"), "dev");
    const tiles = [...document.querySelectorAll<HTMLElement>(".tiles .tile")];
    expect(tiles.map((t) => t.querySelector("h3")?.textContent)).toEqual(["Who may use it", "What runs", "What it can reach", "As whom", "Rules", "Spend this month"]);
    expect(tiles.map((t) => t.querySelector(".provenance")?.textContent)).toEqual(["set here", "toolkit v2", "set here", "set here", "default", "live"]);
    expect(tiles.map((t) => t.querySelector(".answer")?.textContent)).toEqual(["core", "2 agents, 1 skill", "2 MCP servers", "Its own client at wiki", "None of its own", "$0.00 spent"]);
    await sees("Every value says where it comes from");
    const chain = document.querySelector<HTMLElement>('nav.chain[aria-label="Where dev runs"]')!;
    expect([...chain.querySelectorAll(".step .label")].map((l) => l.textContent)).toEqual(["Granted to", "Profile", "Toolkit", "Pods", "Sessions"]);
    await sees("stable v2", () => chain);
    await sees("2 of 2 pods · all on v2", () => chain);
    await sees("2 active · 2 asleep", () => chain);
    expect(link("Granted tocore", chain)!.getAttribute("href")).toBe("#/teams/core/access");
    expect(link("Toolkitstable v2", chain)!.getAttribute("href")).toBe("#/bundles/stable/2");
    expect(link("Pods2 of 2 pods", chain)!.getAttribute("href")).toBe("#/profiles/dev/runtime");
    expect([...document.querySelectorAll('nav.tabs[aria-label="dev\'s tabs"] a')].map((a) => a.textContent)).toEqual(["Overview", "Access", "Agents and skills", "Runtime", "Usage", "History"]);
  });

  it("puts its problems before the tiles, each with the tab that holds the fix", async () => {
    fake.admin.profiles.find((p) => p.name === "ux")!.unpriced = { calls: 14, tokens: 182_400 };
    await open("#/profiles/ux");
    await waitFor(() => heading() === "ux" && says("Who may use it"), "ux");
    const problems = await waitFor(() => document.querySelector<HTMLElement>(".banner.problems"), "the problems");
    await sees("2 problems", () => problems);
    await sees("had no price", () => problems);
    expect(link("See its usage", problems)!.getAttribute("href")).toBe("#/profiles/ux/usage");
    expect(link("See the servers", problems)!.getAttribute("href")).toBe("#/profiles/ux/access");
  });

  it("says which server the toolkit calls as the profile that it names no identity for", async () => {
    await open("#/profiles/ux");
    await waitFor(() => heading() === "ux" && says("Who may use it"), "ux");
    await sees("mcp server wiki is called with client credentials, and the profile gives it no identity in mcpIdentities");
    visit("#/profiles/ux/access");
    await opens("Who it is at MCP servers");
    await sees("It calls no server as itself with client credentials.");
    visit("#/profiles/ux/runtime");
    await sees("kept off these pods");
  });

  it("says which agents exist on it, as its spec.agents rule reads, and carries the rule through a save", async () => {
    await open("#/profiles/ux/agents");
    await waitFor(() => heading() === "ux" && says("Its agents"), "ux");
    await sees("all but build, implementer");
    expect(keptOf({ agents: { deny: ["build"] }, orgMount: true })).toEqual({ agents: { deny: ["build"] } });
  });

  // #1137: calls nobody priced count as free against every budget, and the page says so.
  it("says when calls of this month had no price, and how to give them one", async () => {
    fake.admin.profiles.find((p) => p.name === "ux")!.unpriced = { calls: 14, tokens: 182_400 };
    await open("#/profiles/ux");
    await waitFor(() => heading() === "ux" && says("Who may use it"), "ux");
    await sees("14 calls and 182,400 tokens of this period had no price: set llm.prices on the profile, or let the gateway report the cost.");
    close();

    await open("#/profiles/dev");
    await waitFor(() => heading() === "dev" && says("Who may use it"), "dev");
    expect(says("had no price")).toBe(false);
  });

  it("says what the cluster says of it, a CA its namespace does not have yet included", async () => {
    await open("#/profiles/ux/runtime");
    await opens("Cluster checks");
    await sees("What the cluster says");
    await sees("PlaneCAMissing");
    await sees("the namespace has no troupe-plane-ca yet");
    await sees("14 resources reconciled");
  });
});

// #1497: a WorkerProfile applied to the cluster directly has no row, and its sessions run
// on it; the plane lists it and composes it from its resource.
describe("a profile applied to the cluster directly", () => {
  beforeEach(() => {
    fake.admin.profiles.push({
      name: "fixing",
      resource: true,
      size_class: "standard",
      replicas: 1,
      sessions_per_pod: 4,
      channel: null,
      image: null,
      provisioner: "kubernetes",
      missing_guarantees: [],
      unenforced: false,
      pods: [],
      spec: { llm: { endpoint: "https://models.example.test/v1", model: "big" }, permissions: { deny: ["shell(curl)"] } },
    });
  });

  it("is listed, saying it is read from the cluster", async () => {
    await open("#/profiles");
    await waitFor(() => row("fixing read from the cluster"), "the profile read from the cluster");
    await sees("0 / —", () => row("fixing read from the cluster"));
    await sees("draining", () => row("dev"));
  });

  it("is read from its resource, saying what only a row keeps, and offers no change", async () => {
    await open("#/profiles/fixing");
    await waitFor(() => heading() === "fixing" && says("Who may use it"), "fixing");
    await sees("fixing is read from the cluster: it was applied there directly and the plane keeps no row for it.");
    await sees("0 pods reporting");
    await sees("not kept: the plane has no row for it");
    expect(says("No ceiling: its sessions spend")).toBe(false);
    expect(button("Change fixing")).toBeNull();
    expect(button("Delete fixing")).toBeNull();
    visit("#/profiles/fixing/runtime");
    await sees("big");
    await opens("Cluster checks");
    await sees("Not judged here: the plane judges what it writes");
    expect(says("The cluster policy allows this profile.")).toBe(false);

    close();
    await open("#/profiles/dev");
    await waitFor(() => heading() === "dev" && says("Who may use it"), "dev");
    expect(says("is read from the cluster")).toBe(false);
    expect(says("not kept: the plane has no row for it")).toBe(false);
    await seesButton("Change dev");
  });
});

describe("the editor", () => {
  // #957: a ceiling above what the pods could ever run is saved, and the preview says so with both numbers.
  it("says where the most sessions at once is above what the profile's pods can run, and saves it anyway", async () => {
    await open("#/profiles/dev");
    (await waitFor(() => button("Change dev"), "dev")).click();
    type(await waitFor(() => field("Most sessions at once"), "the editor"), "40");
    button("Preview")!.click();
    await waitFor(() => says("What will happen"), "the preview");
    await sees("dev allows 40 sessions at once, and its pods can run 16 at once (the cluster policy's most replicas): saved as a limit, not a promise, so no more than 16 run.");
    button("Apply")!.click();
    await waitFor(() => fake.admin.profiles.find((p) => p.name === "dev")?.max_sessions === 40, "the ceiling saved");
  });

  it("says nothing of it where nothing bounds the pods", async () => {
    fake.admin.policy.maxReplicas = null;
    await open("#/profiles/dev");
    (await waitFor(() => button("Change dev"), "dev")).click();
    type(await waitFor(() => field("Most sessions at once"), "the editor"), "40");
    button("Preview")!.click();
    await waitFor(() => says("What will happen"), "the preview");
    expect(says("its pods can run")).toBe(false);
  });

  it("changes what it has fields for and keeps every part of the spec it has none for", async () => {
    await open("#/profiles/dev");
    (await waitFor(() => button("Change dev"), "dev")).click();
    const hosts = await waitFor(() => field("Allowed hosts"), "the editor");
    type(hosts, "llm-gw.example.com\nmcp.example.com\nwiki.example.com");
    type(field("URL")!, "https://mcp.example.com/jira/v2");
    await sees("Kept as it is: secretRef, credentialMode.");
    await sees("Carried through unchanged, with no field here:");

    button("Can a pod reach it?")!.click();
    await waitFor(() => says("The egress policy allows mcp.example.com."), "the reachability check");

    button("Preview")!.click();
    await waitFor(() => says("What will happen"), "the preview");
    await sees("spec.egress.fqdns");
    // The plane's diff, of the stored profile with the write laid over it: not its
    // replicas, which no write sends, nor the name, which says which profile.
    expect(says("replicas:")).toBe(false);
    await sees("Applying changes the cluster now.");
    await sees("spec.sessionsPerPod is the plane's to write");

    button("Apply")!.click();
    await waitFor(() => says("Recorded in the audit as profile.put on dev"), "the audit's note");
    const spec = fake.admin.profiles.find((p) => p.name === "dev")!.spec!;
    expect((spec["egress"] as Record<string, unknown>)["fqdns"]).toEqual(["llm-gw.example.com", "mcp.example.com", "wiki.example.com"]);
    expect(spec["mcpIdentities"]).toEqual([
      { server: "wiki", clientId: "troupe-dev", subject: "sys-dev", scope: "wiki.read", tokenUrl: "https://login.example.com/oauth2/token", transitKey: "troupe-dev", keyVersion: 2, algorithm: "RS256" },
    ]);
    expect(spec["github"]).toEqual({ permissions: { contents: "write", pull_requests: "write", checks: "read" } });
    expect(spec["sandboxHints"]).toEqual({ tmpfs: "1Gi" });
    expect((spec["llm"] as Record<string, unknown>)["prices"]).toEqual({ "glm-5.2": { input: 0.5, output: 1.5 } });
    expect(spec["mcpServers"]).toEqual([
      {
        name: "jira",
        url: "https://mcp.example.com/jira/v2",
        credentialRef: "JIRA_TOKEN",
        header: "authorization",
        timeoutMs: 30000,
        secretRef: { name: "jira-mcp", key: "token" },
        credentialMode: "profile",
      },
    ]);
    // What the plane writes is never sent back: the plane refuses it.
    expect("sessionsPerPod" in spec).toBe(false);
    await waitFor(() => says("wiki.example.com") && button("Change dev"), "dev read again");
  });

  // #1385: a server's switch writes actingFor: true, and turned off leaves no key at all.
  it("names the person behind the turn only on a server the profile calls as itself", async () => {
    // dev's server is called with a Secret: the switch would name nobody there.
    await open("#/profiles/dev");
    (await waitFor(() => button("Change dev"), "dev")).click();
    const off = (await waitFor(() => field("Name the person behind the turn"), "the editor")) as HTMLInputElement;
    expect(off.disabled).toBe(true);
    close();

    const dev = fake.admin.profiles.find((p) => p.name === "dev")!;
    const jira = (dev.spec!["mcpServers"] as Record<string, unknown>[])[0]!;
    jira["credentialMode"] = "client_credentials";
    await open("#/profiles/dev");
    (await waitFor(() => button("Change dev"), "dev")).click();
    const actingFor = (await waitFor(() => field("Name the person behind the turn"), "the editor")) as HTMLInputElement;
    expect(actingFor.checked).toBe(false);
    await sees("A repository trigger's calls name nobody.");
    actingFor.click();
    await waitFor(() => (field("Name the person behind the turn") as HTMLInputElement).checked, "the switch on");
    await sees("Kept as it is: secretRef, credentialMode.");

    button("Preview")!.click();
    await waitFor(() => says("What will happen"), "the preview");
    button("Apply")!.click();
    await waitFor(() => says("Recorded in the audit as profile.put on dev"), "the audit's note");
    const servers = () => fake.admin.profiles.find((p) => p.name === "dev")!.spec!["mcpServers"] as Record<string, unknown>[];
    expect(servers()[0]!["actingFor"]).toBe(true);

    // Opened again from what the plane stored, the switch is on.
    await open("#/profiles/dev");
    (await waitFor(() => button("Change dev"), "dev read again")).click();
    const again = (await waitFor(() => field("Name the person behind the turn"), "the editor")) as HTMLInputElement;
    expect(again.checked).toBe(true);
    again.click();
    await waitFor(() => !(field("Name the person behind the turn") as HTMLInputElement).checked, "the switch off");
    button("Preview")!.click();
    await waitFor(() => says("What will happen"), "the preview");
    button("Apply")!.click();
    await waitFor(() => !("actingFor" in servers()[0]!), "the switch's key gone");
  });

  it("maps the form onto the spec over what was loaded, and leaves out what the plane writes", () => {
    const loaded = { llm: { endpoint: "https://a.example.com", prices: { m: { input: 1 } }, extra: 1 }, egress: { fqdns: ["a.example.com"], other: true }, sessionsPerPod: 4, resources: {}, unknown: { x: 1 } };
    const kept = keptOf(loaded);
    expect(kept).toEqual({ llm: { prices: { m: { input: 1 } }, extra: 1 }, egress: { other: true }, unknown: { x: 1 } });
    const draft = draftOf(
      {
        name: "p",
        extends: "",
        image: "registry.example.com/troupe/worker:1",
        sizeClass: "standard",
        maxSessions: "",
        budget: "",
        warmWorkers: "0",
        endpoint: "",
        provider: "",
        model: "",
        smallModel: "",
        maxTokens: "", maxEffort: "",
        secretName: "",
        secretKey: "",
        fqdns: "b.example.com",
        gitHosts: "",
        storageClass: "",
        channel: "",
        orgMount: false,
        repositoryOverridesBundle: false,
        forbidPersonalTools: false,
        memoryProposals: true,
        allowPublic: false,
        denyPaths: "",
        maxPushes: "",
        maxRuns: "",
        maxRepositories: "",
        maxAttempts: "",
        sharing: "",
      },
      [],
      kept,
    );
    expect(draft.max_sessions).toBeNull();
    // Blank is no budget, sent as such; dollars are sent as the plane's millionths.
    expect(draft.budget_micros).toBeNull();
    expect(budgetMicros("120.50")).toBe(120_500_000);
    expect(budgetMicros("a lot")).toBeNaN();
    expect(draft.spec).toEqual({
      llm: { prices: { m: { input: 1 } }, extra: 1 },
      egress: { other: true, fqdns: ["b.example.com"] },
      unknown: { x: 1 },
      orgMount: false,
      repositoryOverridesBundle: false,
      personalTools: "allow",
    });
    // The prices it carries need an endpoint, as the plane holds them to.
    expect(llmWithoutEndpoint(draft.spec!["llm"] as Record<string, unknown>)).toContain("llm.prices is set without an endpoint");
  });

  // #147 slice 4: the fix loop's policy on GitHub has fields; the token's permissions, which
  // have none, are carried through as they were loaded.
  it("maps the fix loop's GitHub policy onto spec.github beside the permissions it carries", () => {
    const loaded = { github: { permissions: { contents: "write" }, allowPublic: true, maxRuns: 4 } };
    const kept = keptOf(loaded);
    expect(kept).toEqual({ github: { permissions: { contents: "write" } } });
    const form = {
      name: "p",
      extends: "",
      image: "registry.example.com/troupe/worker:1",
      sizeClass: "standard",
      maxSessions: "",
      warmWorkers: "0",
      endpoint: "",
      provider: "",
      model: "",
      smallModel: "",
      maxTokens: "", maxEffort: "",
      secretName: "",
      secretKey: "",
      fqdns: "",
      gitHosts: "",
      storageClass: "",
      channel: "",
      orgMount: false,
      repositoryOverridesBundle: false,
      forbidPersonalTools: false,
      memoryProposals: true,
      budget: "",
      allowPublic: false,
      denyPaths: "secrets/\n *.tfstate \n",
      maxPushes: "3",
      maxRuns: "",
      maxRepositories: "",
      maxAttempts: "",
      sharing: "",
    };
    // Public repositories turned off: absent, which is off; the cap of runs taken away.
    expect(draftOf(form, [], kept).spec!["github"]).toEqual({ permissions: { contents: "write" }, denyPaths: ["secrets/", "*.tfstate"], maxPushes: 3 });
    // A profile that extends another says false, or its parent's true would hold.
    expect(draftOf({ ...form, extends: "base", denyPaths: "", maxPushes: "" }, [], kept).spec!["github"]).toEqual({ permissions: { contents: "write" }, allowPublic: false });
    expect(draftOf({ ...form, extends: "base", allowPublic: null, denyPaths: "", maxPushes: "" }, [], kept).spec!["github"]).toEqual({ permissions: { contents: "write" } });
  });

  it("reads a profile's GitHub policy, and edits it behind the plane's preview", async () => {
    await open("#/profiles/dev");
    (await waitFor(() => button("Change dev"), "dev")).click();
    type(await waitFor(() => field("Paths a push never carries"), "the editor"), "secrets/");
    type(field("Pushes a run may make")!, "4");
    type(field("Public repositories")!, "true");
    button("Preview")!.click();
    await waitFor(() => says("What will happen"), "the preview");
    await sees("spec.github.maxPushes");
    button("Apply")!.click();
    await waitFor(() => says("Recorded in the audit as profile.put on dev"), "the audit's note");
    const github = fake.admin.profiles.find((p) => p.name === "dev")!.spec!["github"] as Record<string, unknown>;
    expect(github).toMatchObject({ allowPublic: true, denyPaths: ["secrets/"], maxPushes: 4 });
    visit("#/profiles/dev/access");
    await waitFor(() => says("pushes and pull requests allowed"), "dev read again");
    await sees("secrets/, and");
    await sees(".env, .env.*, *.pem");
  });

  // #965: a profile refuses its sessions' proposals to shared memory; absent is the setting's.
  it("switches memory proposals off for a profile's sessions, behind the plane's preview", async () => {
    await open("#/profiles/dev/runtime");
    await waitFor(() => heading() === "dev" && says("Agents may propose memory"), "dev");
    await sees("as the platform setting says");
    button("Change dev")!.click();
    const switched = (await waitFor(() => field("Agents may propose memory"), "the editor")) as HTMLSelectElement;
    expect([...switched.options].map((o) => o.textContent)).toEqual(["as the platform setting says", "refused for its sessions"]);
    type(switched, "false");
    button("Preview")!.click();
    await waitFor(() => says("What will happen"), "the preview");
    await sees("spec.memoryProposals");
    button("Apply")!.click();
    await waitFor(() => says("Recorded in the audit as profile.put on dev"), "the audit's note");
    expect(fake.admin.profiles.find((p) => p.name === "dev")!.spec!["memoryProposals"]).toBe(false);
    await waitFor(() => says("refused for its sessions"), "dev read again");
  });

  // #1080: how much output one model call on the profile's pods asks for, beside the models.
  it("sets the output a model call asks for, behind the plane's preview, and reads it back", async () => {
    await open("#/profiles/dev/runtime");
    await waitFor(() => heading() === "dev" && says("Output per model call"), "dev");
    await sees("Troupe's default, 8192 tokens");
    button("Change dev")!.click();
    type(await waitFor(() => field("Output per model call, in tokens"), "the editor"), "32000");
    button("Preview")!.click();
    await waitFor(() => says("What will happen"), "the preview");
    await sees("spec.llm.maxTokens");
    button("Apply")!.click();
    await waitFor(() => says("Recorded in the audit as profile.put on dev"), "the audit's note");
    expect((fake.admin.profiles.find((p) => p.name === "dev")!.spec!["llm"] as Record<string, unknown>)["maxTokens"]).toBe(32000);
    await waitFor(() => says("at most 32000 tokens"), "dev read again");
    button("Change dev")!.click();
    expect(((await waitFor(() => field("Output per model call, in tokens"), "the editor")) as HTMLInputElement).value).toBe("32000");
  });

  // #1520: the highest reasoning effort a session may ask for, set, read back and taken off.
  it("sets and clears the most reasoning effort, leaving every other key as it was", async () => {
    await open("#/profiles/dev/runtime");
    await waitFor(() => heading() === "dev" && says("Most reasoning effort"), "dev");
    await sees("no limit");
    const llm = () => fake.admin.profiles.find((p) => p.name === "dev")!.spec!["llm"] as Record<string, unknown>;
    const before = { ...llm() };
    const set = async (word: string): Promise<void> => {
      button("Change dev")!.click();
      const select = (await waitFor(() => field("Most reasoning effort"), "the editor")) as HTMLSelectElement;
      type(select, word);
      button("Preview")!.click();
      await waitFor(() => says("What will happen"), "the preview");
      await sees("spec.llm.maxEffort");
      button("Apply")!.click();
      await waitFor(() => says("Recorded in the audit as profile.put on dev"), "the audit's note");
    };
    await set("medium");
    expect(llm()).toEqual({ ...before, maxEffort: "medium" });
    await waitFor(() => says("up to medium"), "dev read again");
    await set("");
    await waitFor(() => llm()["maxEffort"] === undefined, "the ceiling taken off");
    expect(llm()).toEqual(before);
  });

  it("says at the endpoint, before anything is sent, that model settings need one", async () => {
    await open("#/profiles/dev");
    (await waitFor(() => button("Change dev"), "dev")).click();
    const { calls, restore } = recordCalls();
    try {
      type(await waitFor(() => field("Endpoint"), "the editor"), "");
      await waitFor(() => says("llm.provider, llm.model, llm.smallModel, llm.secretRef and llm.prices are set without an endpoint"), "the rule at the field");
      expect((await seesField("Endpoint")).getAttribute("aria-invalid")).toBe("true");
      expect((await seesButton("Preview")).disabled).toBe(true);
      expect(calls.some((c) => c.method === "admin.profile.preview" || c.method === "admin.profile.put")).toBe(false);
      type(field("Endpoint")!, "https://llm-gw.example.com/v2");
      await waitFor(() => !says("set without an endpoint") && !button("Preview")!.disabled, "the rule satisfied");
    } finally {
      restore();
    }
  });

  it("offers the plane's provider types and size classes, and says what the chosen type asks of the form", async () => {
    await open("#/profiles/dev");
    (await waitFor(() => button("Change dev"), "dev")).click();
    const provider = await waitFor(() => { const f = field("Provider"); return f instanceof HTMLSelectElement ? f : null; }, "the provider's choice");
    const offered = [...provider.options].map((o) => o.value).filter(Boolean);
    // The protocol's one list, as the plane answers it, and nothing typed by hand.
    expect(offered).toEqual(PROVIDER_TYPES.map((t) => t["name"]));
    expect(provider.value).toBe("openai");
    type(provider, "azure_openai");
    await waitFor(() => says("azure_openai has no address of its own: the endpoint is required"), "what azure asks");
    type(provider, "ollama");
    await waitFor(() => says("ollama takes no key"), "what ollama asks");
    const size = field("How demanding") as HTMLSelectElement;
    expect([...size.options].map((o) => o.textContent)).toEqual(["standard · 4 sessions a worker", "heavy · 2 sessions a worker"]);
  });

  it("makes a profile and deletes one, each previewed, confirmed and shown as the audit recorded it", async () => {
    await open("#/profiles");
    (await waitFor(() => button("New profile"), "the list")).click();
    const name = await waitFor(() => field("Name"), "the new profile's form");
    type(name, "dev");
    await waitFor(() => says("dev is a profile already; open it to change it."), "the name refused");
    type(name, "batch");
    type(field("Image")!, "registry.example.com/troupe/worker:0.18.0-beta");
    button("Preview")!.click();
    await waitFor(() => says("What will happen") && says("No team may use batch until a platform admin grants it"), "the preview");
    button("Create batch")!.click();
    await waitFor(() => says("Recorded in the audit as profile.put on batch"), "the audit's note");
    await waitFor(() => row("batch"), "batch in the list");
    expect(fake.admin.profiles.some((p) => p.name === "batch")).toBe(true);

    visit("#/profiles/batch");
    (await waitFor(() => button("Delete batch"), "batch's page")).click();
    await waitFor(() => says("Type batch to confirm"), "the typed confirmation");
    await sees("No team is granted it.");
    const confirm = button("Delete batch")!;
    expect(confirm.disabled).toBe(true);
    type(field("Type batch to confirm")!, "batch");
    await waitFor(() => !button("Delete batch")!.disabled, "the name typed");
    button("Delete batch")!.click();
    await waitFor(() => says("Recorded in the audit as profile.delete on batch") && says("batch is no longer a profile"), "the audit's note");
    expect(fake.admin.profiles.some((p) => p.name === "batch")).toBe(false);
  });

  it("warns that deleting a profile takes it from every team granted it", async () => {
    await open("#/profiles/ux");
    (await waitFor(() => button("Delete ux"), "ux")).click();
    await waitFor(() => says("Every grant goes: core, design lose ux."), "the warning");
    await sees("turn read-only rather than being erased");
  });
});

describe("a profile that extends another", () => {
  // data-team extends dev: it sets a ceiling, a model and one more host, and has the rest from dev.
  const dataTeam = {
    name: "data-team",
    extends: "dev",
    max_sessions: 40,
    spec: { llm: { model: "small" }, egress: { fqdns: ["wiki.example.com"] } },
  };

  const cell = (text: string): HTMLTableRowElement | undefined => [...document.querySelectorAll<HTMLTableRowElement>("table.where-from tbody tr")].find((r) => (r.cells[1]?.textContent ?? "") === text);

  it("is read as it is in effect, each field with the profile it came from", async () => {
    await fake.admin.call(PEOPLE.alice.subject, "admin.profile.put", { profile: dataTeam });
    await open("#/profiles/data-team");
    await waitFor(() => heading() === "data-team" && says("Where each field comes from"), "data-team");
    expect(link("dev")!.getAttribute("href")).toBe("#/profiles/dev");
    await sees("dev → data-team.");
    // Added: dev's hosts, then data-team's.
    expect(cell("llm-gw.example.com")!.cells[2]!.textContent).toBe("dev");
    expect(cell("wiki.example.com")!.cells[2]!.textContent).toBe("data-team");
    // Replaced where data-team sets it; narrowed where it asks for more than dev allows.
    expect(cell("small")!.cells[0]!.textContent).toBe("spec.llm.model");
    expect(cell("https://llm-gw.example.com/v1")!.cells[2]!.textContent).toBe("dev");
    expect(cell("12")!.cells[0]!.textContent).toBe("max_sessions");
    // dev's key is dev's own, which is said rather than left silent.
    await sees("set llm.secretRef to a Secret of data-team's");
    // The sections read what its pods run.
    await sees("llm-gw.example.com, mcp.example.com, wiki.example.com");

    visit("#/profiles/dev");
    await waitFor(() => heading() === "dev" && says("Extended by"), "dev");
    expect(link("data-team")!.getAttribute("href")).toBe("#/profiles/data-team");
    await sees("A change here reaches it after a preview.");
  });

  it("is made in the editor by naming what it extends, and leaves the rest to it", async () => {
    await open("#/profiles");
    (await waitFor(() => button("New profile"), "the list")).click();
    type(await waitFor(() => field("Name"), "the new profile's form"), "data-team");
    const parent = await waitFor(() => { const f = field("Extends"); return f instanceof HTMLSelectElement && f.options.length > 1 ? f : null; }, "the profiles it may extend");
    type(parent, "dev");
    await waitFor(() => says("What data-team leaves empty is dev's"), "what extending means");
    expect((field("How demanding") as HTMLSelectElement).value).toBe("");
    type(field("Allowed hosts")!, "wiki.example.com");
    // No image of its own: it is dev's.
    (await seesEnabled("Preview")).click();
    await waitFor(() => says("What will happen") && says("extends"), "the preview");
    button("Create data-team")!.click();
    await waitFor(() => says("Recorded in the audit as profile.put on data-team"), "the audit's note");

    const made = fake.admin.profiles.find((p) => p.name === "data-team")!;
    expect(made.extends).toBe("dev");
    expect(made.image).toBe("registry.example.com/troupe/worker:0.17.0-beta");
    expect((made.spec!["egress"] as Record<string, unknown>)["fqdns"]).toEqual(["llm-gw.example.com", "mcp.example.com", "wiki.example.com"]);
    // What it wrote is what it sets, and no more: the switches are dev's.
    expect(made.own!["image"]).toBe("");
    expect("orgMount" in (made.own!["spec"] as Record<string, unknown>)).toBe(false);
  });

  it("sees a change to its parent in the preview, and has it once it is applied", async () => {
    await fake.admin.call(PEOPLE.alice.subject, "admin.profile.put", { profile: dataTeam });
    await open("#/profiles/dev");
    (await waitFor(() => button("Change dev"), "dev")).click();
    type(await waitFor(() => field("Allowed hosts"), "the editor"), "llm-gw.example.com\nmcp.example.com\nhooks.example.com");
    button("Preview")!.click();
    await waitFor(() => says("What will happen") && says("data-team: spec.egress.fqdns"), "data-team in the preview");
    await sees("data-team extends dev: applying writes it again with spec.egress.fqdns as above");
    expect((fake.admin.profiles.find((p) => p.name === "data-team")!.spec!["egress"] as Record<string, unknown>)["fqdns"]).toEqual(["llm-gw.example.com", "mcp.example.com", "wiki.example.com"]);

    button("Apply")!.click();
    await waitFor(() => says("Recorded in the audit as profile.put on dev"), "the audit's note");
    expect((fake.admin.profiles.find((p) => p.name === "data-team")!.spec!["egress"] as Record<string, unknown>)["fqdns"]).toEqual(["llm-gw.example.com", "mcp.example.com", "hooks.example.com", "wiki.example.com"]);
  });

  it("writes an entry the organisation's channel gave as the organisation's, linking the channel and no profile", async () => {
    const skill = { name: "house-style", files: { "SKILL.md": "---\nname: house-style\n---\nWrite plainly." } };
    await fake.admin.call(PEOPLE.alice.subject, "admin.bundle.publish", { channel: "org", content: { schema: 1, agents: [], skills: [skill], mcp_servers: [] } });
    await fake.admin.call(PEOPLE.alice.subject, "admin.setting.put", { key: "organisation_channel", value: "org" });
    await open("#/profiles/dev/agents");
    await opens("The toolkit its pods load: composed");
    const row = await waitFor(() => [...document.querySelectorAll<HTMLTableRowElement>("table.bundle-in-effect tbody tr")].find((r) => (r.cells[1]?.textContent ?? "") === "house-style"), "house-style");
    expect(row!.cells[2]?.textContent).toBe("the organisation on org");
    expect(row!.cells[2]?.querySelector("a")?.getAttribute("href")).toBe("#/bundles/org");
    await sees("org (the organisation's)");
  });

  it("lists the toolkit its pods load, each entry with the profile whose channel gave it", async () => {
    const analyst = { name: "analyst", definition: "---\nmode: primary\ndescription: Analyses.\n---\nYou analyse." };
    const clash = { name: "jira", url: "https://mcp.example.com/other-jira" };
    const warehouse = { name: "warehouse", url: "https://mcp.example.com/warehouse" };
    const published = await fake.admin.call(PEOPLE.alice.subject, "admin.bundle.publish", { channel: "data", content: { schema: 1, agents: [analyst], skills: [], mcp_servers: [clash, warehouse] } });
    expect("result" in published).toBe(true);
    await fake.admin.call(PEOPLE.alice.subject, "admin.profile.put", { profile: { ...dataTeam, spec: { ...dataTeam.spec, configBundleChannel: "data" } } });
    await open("#/profiles/data-team/agents");
    await opens("The toolkit its pods load: composed");
    await sees("One toolkit, composed by the plane from stable (dev's) and data (data-team's)");
    const from = (name: string) => [...document.querySelectorAll<HTMLTableRowElement>("table.bundle-in-effect tbody tr")].find((r) => (r.cells[1]?.textContent ?? "") === name)?.cells[2]?.textContent;
    expect(from("pr-reviewer")).toBe("dev on stable");
    expect(from("analyst")).toBe("data-team on data");
    expect(from("warehouse")).toBe("data-team on data");
    // data's jira has dev's name and does not say override: dev's is kept, and that is said.
    expect(from("jira")).toBe("dev on stable");
    // The plane's own sentence, shown as it is written: it says bundle, as the protocol does.
    await sees("say override: true on it in data's bundle to replace it");
    // Its pods' channel is not one anybody publishes to.
    expect("error" in (await fake.admin.call(PEOPLE.alice.subject, "admin.bundle.publish", { channel: "profile:data-team", content: { schema: 1 } }))).toBe(true);
  });

  it("has a monthly budget set, previewed and audited, and below its parent's only", async () => {
    await fake.admin.call(PEOPLE.alice.subject, "admin.profile.put", { profile: dataTeam });
    await open("#/profiles/dev/usage");
    await waitFor(() => heading() === "dev" && says("Monthly budget"), "dev");
    await sees("no ceiling: its sessions spend what their people and teams have");

    button("Change dev")!.click();
    type(await waitFor(() => field("Monthly budget, in dollars"), "the editor"), "500");
    button("Preview")!.click();
    await waitFor(() => says("What will happen") && says("budget_micros"), "the preview");
    await sees("Its sessions may spend $500.00 a month from now");
    // data-team has it from dev, and is told so in the preview.
    await sees("data-team: budget_micros");
    button("Apply")!.click();
    await waitFor(() => says("Recorded in the audit as profile.put on dev"), "the audit's note");
    expect(fake.admin.profiles.find((p) => p.name === "dev")!.budget_micros).toBe(500_000_000);
    expect(fake.admin.profiles.find((p) => p.name === "data-team")!.budget_micros).toBe(500_000_000);

    visit("#/profiles/data-team/usage");
    await waitFor(() => heading() === "data-team" && says("$500.00 a month, from dev"), "data-team's budget, from dev");
    await sees("from dev", () => document.querySelector(".fields .provenance"));
    visit("#/profiles/data-team");
    await waitFor(() => says("Spend this month"), "data-team's tiles");
    await sees("the cap is dev's");

    // Higher than dev's: refused, in the plane's words, before anything is written.
    (await waitFor(() => button("Change data-team"), "data-team")).click();
    type(await waitFor(() => field("Monthly budget, in dollars"), "the editor"), "800");
    button("Preview")!.click();
    await waitFor(() => says("a profile that extends another can only lower its budget"), "the refusal");
    expect(fake.admin.profiles.find((p) => p.name === "data-team")!.budget_micros).toBe(500_000_000);
  });

  // #965: a parent whose sessions may not propose to shared memory keeps its child from it,
  // whatever the child says; the page says whose refusal it is, and the preview why.
  it("has its parent's refusal of memory proposals, which the preview says it cannot undo", async () => {
    fake.admin.profiles.find((p) => p.name === "dev")!.spec!["memoryProposals"] = false;
    await fake.admin.call(PEOPLE.alice.subject, "admin.profile.put", { profile: { ...dataTeam, spec: { ...dataTeam.spec, memoryProposals: true } } });
    await open("#/profiles/data-team/runtime");
    await waitFor(() => heading() === "data-team" && says("Agents may propose memory"), "data-team");
    await sees("refused for its sessions, as dev says");
    await sees("from dev", () => [...document.querySelectorAll(".fields > div")].find((d) => d.textContent?.includes("Agents may propose memory")) ?? null);

    button("Change data-team")!.click();
    const switched = (await waitFor(() => field("Agents may propose memory"), "the editor")) as HTMLSelectElement;
    expect(switched.value).toBe("true");
    expect([...switched.options].map((o) => o.textContent)).toEqual(["dev's", "as the platform setting says", "refused for its sessions"]);
    button("Preview")!.click();
    await waitFor(() => says("What will happen"), "the preview");
    await sees("data-team sets memoryProposals to true, and dev's false holds: a profile cannot undo a restriction of the profile it extends.");
  });

  // #1080: a parent's output cap holds below it; a child's higher one is said, not obeyed.
  it("has its parent's output cap, which the preview says a higher one of its own cannot raise", async () => {
    (fake.admin.profiles.find((p) => p.name === "dev")!.spec!["llm"] as Record<string, unknown>)["maxTokens"] = 16000;
    await fake.admin.call(PEOPLE.alice.subject, "admin.profile.put", { profile: dataTeam });
    await open("#/profiles/data-team/runtime");
    await waitFor(() => heading() === "data-team" && says("at most 16000 tokens"), "data-team");

    button("Change data-team")!.click();
    type(await waitFor(() => field("Output per model call, in tokens"), "the editor"), "64000");
    button("Preview")!.click();
    await waitFor(() => says("What will happen"), "the preview");
    await sees("data-team sets llm.maxTokens to 64000, and dev's 16000 holds: a profile cannot raise a limit of the profile it extends.");
  });

  it("keeps its parent from being deleted while it extends it", async () => {
    await fake.admin.call(PEOPLE.alice.subject, "admin.profile.put", { profile: dataTeam });
    await open("#/profiles/dev");
    (await waitFor(() => button("Delete dev"), "dev")).click();
    await waitFor(() => says("data-team extends dev, so the plane refuses this"), "the warning");
    type(field("Type dev to confirm")!, "dev");
    await waitFor(() => !button("Delete dev")!.disabled, "the name typed");
    button("Delete dev")!.click();
    await waitFor(() => says("make it extend another profile, or none, before deleting dev"), "the refusal");
    expect(fake.admin.profiles.some((p) => p.name === "dev")).toBe(true);
  });
});

describe("a plane in gitops mode", () => {
  it("shows the profiles locked, with where they come from and why, and offers no change", async () => {
    fake.admin.mode = "gitops";
    fake.admin.gitopsSource = "https://git.example.com/platform/troupe.git";
    fake.admin.profiles.find((p) => p.name === "heavy")!.gitops = { generation: 3, problem: "refused", reasons: ["image registry.example.test/w:1 is not from a repository the cluster policy allows"] };
    fake.admin.profiles.find((p) => p.name === "dev")!.gitops = { generation: 7, problem: null, reasons: [] };
    await open("#/profiles");
    await waitFor(() => row("dev") && says("Held in a repository"), "the locked list");
    await sees("https://git.example.com/platform/troupe.git");
    await sees("refused", () => row("heavy"));
    expect(button("New profile")).toBeNull();

    visit("#/profiles/dev");
    await waitFor(() => heading() === "dev" && says("Held in a repository · generation 7"), "dev, locked");
    const chip = document.querySelector<HTMLAnchorElement>("a.status.chip")!;
    expect(chip.getAttribute("href")).toBe("https://git.example.com/platform/troupe.git");
    expect(chip.title).toContain("a change to it is a commit there");
    expect(button("Change dev")).toBeNull();
    expect(button("Delete dev")).toBeNull();

    visit("#/profiles/heavy");
    await waitFor(() => heading() === "heavy" && says("The plane refused the resource"), "heavy, refused");
    await sees("is not from a repository the cluster policy allows");
  });

  it("offers deleting only a row the cluster has no resource for", async () => {
    fake.admin.mode = "gitops";
    fake.admin.profiles.find((p) => p.name === "build-box")!.gitops = { generation: null, problem: "missing", reasons: [] };
    await open("#/profiles/build-box");
    await waitFor(() => heading() === "build-box" && says("The cluster has no resource for it"), "build-box, missing");
    expect(button("Change build-box")).toBeNull();
    (await waitFor(() => button("Delete build-box's row"), "the row's delete")).click();
    await waitFor(() => says("this deletes the plane's row and nothing else"), "the preview");
  });
});

// #1568: the page is layered: a tab a kind of fact, a fold for what is asked for seldom,
// a sheet for one thing's text, and nothing the flat page said is gone.
describe("a profile's tabs", () => {
  const card = (agent: string): HTMLElement | null => document.querySelector<HTMLElement>(`article.agent-card[aria-label="${agent}"]`);
  const dialog = (): HTMLElement | null => document.querySelector<HTMLElement>('[role="dialog"]');
  const foldWith = (words: string): HTMLButtonElement | null => [...document.querySelectorAll<HTMLButtonElement>("button.fold-summary")].find((b) => b.textContent?.includes(words)) ?? null;

  it("keeps the first view to the tiles and the chain: no table, no field list, until a tab is opened", async () => {
    await open("#/profiles/dev");
    await waitFor(() => heading() === "dev" && says("Spend this month"), "dev");
    // at once: the tiles are drawn by the render the wait saw, and a table would be with them.
    expect(document.querySelectorAll(".page table, .page dl.fields")).toHaveLength(0);
    expect(document.querySelectorAll(".tiles .tile")).toHaveLength(6);
    expect(link("Access")!.getAttribute("href")).toBe("#/profiles/dev/access");
  });

  it("draws the agents as cards, opens one's prompt in a sheet, and folds the built-ins it does not offer", async () => {
    await open("#/profiles/dev/agents");
    const reviewer = await waitFor(() => card("pr-reviewer"), "pr-reviewer's card");
    await sees("Reviews a pull request against the checklist.", () => reviewer);
    await sees("primary · delegates to docs-writer", () => reviewer);
    await sees("Skills: none of its own · model: the session's", () => reviewer);
    await sees("toolkit v2", () => reviewer);
    await sees("Shipped with Troupe", () => card("build"));
    await sees("Skills in its toolkit: review-checklist");
    (await seesButton("Read its prompt", reviewer)).click();
    const sheet = await waitFor(dialog, "the sheet");
    await sees("pr-reviewer's prompt", () => sheet);
    await sees("You review pull requests.", () => sheet);
    (await seesButton("Close", sheet)).click();
    await waitFor(() => !dialog(), "the sheet closed");
    // Troupe's other built-ins are there to read, behind a fold, with a copy offered for each.
    const builtins = await waitFor(() => foldWith("not offered here"), "the built-ins' fold");
    // at once: the fold is drawn by the render the wait saw, and what it holds is not in the page until it opens.
    expect(card("implementer")).toBeNull();
    builtins.click();
    await sees("Copy implementer into stable");
    (await seesButton("Read its prompt", await waitFor(() => card("implementer"), "implementer's card"))).click();
    await sees("implementer's prompt", () => dialog());
  });

  it("lists its history: the toolkit's versions, its own changes with the diff, and its grants", async () => {
    await fake.admin.call(PEOPLE.alice.subject, "admin.profile.put", { profile: { name: "dev", image: "registry.example.com/troupe/worker:0.17.0-beta", max_sessions: 20 } });
    await open("#/profiles/dev/history");
    await sees("Toolkit stable v2 published by alice@example.com: 2 agents, 1 skill, 2 servers");
    expect(link("v2's content")!.getAttribute("href")).toBe("#/bundles/stable/2");
    await sees("Granted to core by Alice");
    expect(link("core's access")!.getAttribute("href")).toBe("#/teams/core/access");
    await sees("Alice changed it: max_sessions");
    await opens("Show the diff");
    await sees("max_sessions: 20");
    const when = [...document.querySelectorAll<HTMLTableRowElement>("table.history tbody tr")].map((r) => r.cells[0]!.textContent!);
    expect([...when].sort().reverse()).toEqual(when);
  });

  it("says in the chain which toolkit the pods are on, and in the problems where they are behind it", async () => {
    await open("#/profiles/heavy");
    await waitFor(() => heading() === "heavy" && says("Spend this month"), "heavy");
    const chain = document.querySelector<HTMLElement>("nav.chain")!;
    await sees("canary v1", () => chain);
    await sees("1 of 2 pods · all on v1", () => chain);
    expect(document.querySelector(".banner.problems")).toBeNull();
    close();

    // A publish the pods have not loaded yet: the chain says how many are behind, the problems say so with the pods' tab.
    await fake.admin.call(PEOPLE.alice.subject, "admin.bundle.publish", { channel: "canary", content: { schema: 1, agents: [], skills: [], mcp_servers: [] } });
    await open("#/profiles/heavy");
    await waitFor(() => heading() === "heavy" && says("Spend this month"), "heavy again");
    await sees("1 of 2 pods · 1 behind", () => document.querySelector("nav.chain"));
    await sees("1 pod is not on v2 yet: sessions landing there are offered an older tool list until it loads the version the plane sent.", () => document.querySelector(".banner.problems"));
    expect(link("See the pods", document.querySelector(".banner.problems")!)!.getAttribute("href")).toBe("#/profiles/heavy/runtime");

    // The pods table says the same of the pod itself, beside the toolkit it reports.
    await open("#/profiles/heavy/runtime");
    const row = await waitFor(() => [...document.querySelectorAll<HTMLTableRowElement>("tbody tr")].find((r) => r.cells[0]?.textContent === "troupe-w-heavy-0"), "heavy's pod");
    await sees("sha256:c4a7e9d2 · behind v2: offers sessions an older tool list until it loads the version the plane sent", row);
  });
});

describe("a profile's permission rules", () => {
  const ruleRow = (action: string, n: number): HTMLElement | null => document.querySelector<HTMLElement>(`form.profile-editor [aria-label="${action} rule ${n}"]`);
  const inEffect = (action: string): HTMLElement | null => document.querySelector<HTMLElement>(`ul.rules-in-effect[aria-label="${action} rules"]`);
  const ruleCell = (text: string): HTMLTableRowElement | undefined => [...document.querySelectorAll<HTMLTableRowElement>("table.where-from tbody tr")].find((r) => (r.cells[1]?.textContent ?? "") === text);

  it("are added in the editor, a malformed one refused at its field in the plane's words, and saved through the preview", async () => {
    await open("#/profiles/dev/access");
    await waitFor(() => heading() === "dev" && says("Permission rules"), "dev");
    await sees("None: the organisation's rules and each person's own decide.");

    button("Change dev")!.click();
    (await waitFor(() => button("Add a deny rule"), "the editor")).click();
    type(await waitFor(() => ruleRow("deny", 1) && field("Tool", ruleRow("deny", 1)!), "the new row"), "Bash");
    await waitFor(() => says("Bash is another tool's name for it; Troupe's is shell, as in shell(...)", ruleRow("deny", 1)!), "the tool refused");
    expect((await seesButton("Preview")).disabled).toBe(true);

    type(field("Tool", ruleRow("deny", 1)!)!, "shell");
    type(field("Pattern", ruleRow("deny", 1)!)!, "curl");
    await waitFor(() => !button("Preview")!.disabled, "the rule fixed");
    button("Preview")!.click();
    await waitFor(() => says("What will happen"), "the preview");
    await sees("spec.permissions");
    await sees("Every session on dev refuses shell(curl), whatever a person's own rules allow.");
    expect(fake.admin.profiles.find((p) => p.name === "dev")!.spec!["permissions"]).toBeUndefined();

    button("Apply")!.click();
    await waitFor(() => says("Recorded in the audit as profile.put on dev"), "the audit's note");
    const spec = fake.admin.profiles.find((p) => p.name === "dev")!.spec!;
    // Only the list that holds a rule is sent; the rest of the spec is carried as it was.
    expect(spec["permissions"]).toEqual({ deny: ["shell(curl)"] });
    expect(spec["sandboxHints"]).toEqual({ tmpfs: "1Gi" });
    await waitFor(() => inEffect("deny"), "the rule on dev's page");
    expect(inEffect("deny")!.textContent).toBe("deny shell(curl)");
    visit("#/profiles/dev/runtime");
    await opens("Everything else in its spec");
    await sees("sandboxHints.tmpfs");
  });

  it("are refused by the plane, rule by rule, in the same words", async () => {
    const refused = await fake.admin.call(PEOPLE.alice.subject, "admin.profile.put", {
      profile: { name: "rules", image: "registry.example.com/troupe/worker:0.17.0-beta", spec: { permissions: { deny: ["Bash(ls)"], ask: ["shell(npm test:*)"] } } },
    });
    expect("error" in refused).toBe(true);
    const text = JSON.stringify(refused);
    expect(text).toContain("permissions.ask: shell(npm test:*): drop the :*");
    expect(text).toContain("permissions.deny: Bash is another tool's name for it");
    expect(fake.admin.profiles.some((p) => p.name === "rules")).toBe(false);
  });

  it("of a parent hold in a profile that extends it, which adds its own and cannot take the parent's away", async () => {
    fake.admin.profiles.find((p) => p.name === "dev")!.spec!["permissions"] = { deny: ["shell(curl)"] };
    await fake.admin.call(PEOPLE.alice.subject, "admin.profile.put", { profile: { name: "data-team", extends: "dev", spec: { egress: { fqdns: ["wiki.example.com"] } } } });
    await open("#/profiles/data-team");
    await waitFor(() => heading() === "data-team" && ruleCell("shell(curl)"), "data-team's fields");
    expect(ruleCell("shell(curl)")!.cells[0]!.textContent).toBe("spec.permissions.deny");
    expect(ruleCell("shell(curl)")!.cells[2]!.textContent).toBe("dev");
    // The tile says whose the rules are; the Access tab says each with the profile it came from.
    await sees("from dev", () => [...document.querySelectorAll(".tile")].find((t) => t.querySelector("h3")?.textContent === "Rules") ?? null);
    visit("#/profiles/data-team/access");
    await waitFor(() => inEffect("deny"), "data-team's rules");
    expect(inEffect("deny")!.textContent).toBe("deny shell(curl) — from dev");
    expect(link("dev", inEffect("deny")!)!.getAttribute("href")).toBe("#/profiles/dev");

    // Its editor holds what it wrote: dev's rule is said, and is no row it could remove.
    button("Change data-team")!.click();
    await waitFor(() => button("Add a deny rule"), "the editor");
    expect(ruleRow("deny", 1)).toBeNull();
    await sees("Added to what it has from dev: shell(curl).");
    button("Add a deny rule")!.click();
    type(await waitFor(() => ruleRow("deny", 1) && field("Tool", ruleRow("deny", 1)!), "the new row"), "shell");
    type(field("Pattern", ruleRow("deny", 1)!)!, "rm -rf");
    await waitFor(() => !button("Preview")!.disabled, "the rule typed");
    button("Preview")!.click();
    await waitFor(() => says("What will happen"), "the preview");
    await sees("Every session on data-team refuses shell(rm -rf)");
    button("Apply")!.click();
    await waitFor(() => says("Recorded in the audit as profile.put on data-team"), "the audit's note");

    const made = fake.admin.profiles.find((p) => p.name === "data-team")!;
    expect((made.own!["spec"] as Record<string, unknown>)["permissions"]).toEqual({ deny: ["shell(rm -rf)"] });
    expect(made.spec!["permissions"]).toEqual({ deny: ["shell(curl)", "shell(rm -rf)"] });
    await waitFor(() => inEffect("deny") && says("shell(rm -rf)", inEffect("deny")!), "the rules read again");
    expect([...inEffect("deny")!.querySelectorAll("li")].map((li) => li.textContent)).toEqual(["deny shell(curl) — from dev", "deny shell(rm -rf) — its own"]);
  });
});
