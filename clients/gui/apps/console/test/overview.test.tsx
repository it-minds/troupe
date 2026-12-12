// The overview answers four questions in order: what needs me (one row per cause, worst
// first, each with where it is fixed), what is running (the fleet in one table), what changed
// and what was spent this month; behind folds each team's spend and the key manager. From
// `admin.overview`, with the runs nobody has read from `admin.sessions.list`, scoped by the
// plane to what the person administers (#1570).

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { App } from "../src/App";
import { PEOPLE, freshBrowser, link, opens, render, says, sees, signedInAs, startFake, visit, waitFor } from "./support";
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

/** The rows of what needs attention: one per cause. */
const items = (): HTMLElement[] => [...document.querySelectorAll<HTMLElement>("ul.attention > li")];
const tile = (label: string): HTMLElement | null => [...document.querySelectorAll<HTMLElement>(".tile")].find((t) => t.querySelector(".label")?.textContent === label) ?? null;
const row = (profile: string): HTMLElement | null => [...document.querySelectorAll<HTMLElement>("table.fleet tbody tr")].find((r) => r.querySelector("td")?.textContent === profile) ?? null;

describe("the overview", () => {
  it("is where the console opens, and answers what needs me first, as causes, worst first, each with where it is fixed", async () => {
    await signedInAs(fake, PEOPLE.alice);
    unmount = render(<App />).unmount;
    await waitFor(() => items().length > 0, "what needs attention");
    expect(document.querySelector("h1")?.textContent).toBe("Overview");

    const said = items().map((i) => i.textContent ?? "");
    // design is over its ceiling, the one thing at rank zero: its own sentence, first.
    expect(said[0]).toContain("At ceiling");
    expect(said[0]).toContain("design is at its monthly ceiling");
    expect(link("design's limits")!.getAttribute("href")).toBe("#/teams/design/limits");
    // Two pods are not healthy (build-box-0 never reported, dev-1 drains): one row, the sum,
    // the pods folded under it, each with its own link, and one link to where they all are.
    const pods = items().find((i) => says("Pods not healthy", i))!;
    expect(pods.textContent).toContain("Pods not healthy · 2");
    expect(pods.textContent).toContain("2 pods are not healthy: 1 never reported, 1 draining.");
    expect(pods.textContent).not.toContain("troupe-w-dev-1 on dev is draining");
    expect(link("Pods", pods)!.getAttribute("href")).toBe("#/pods");
    await opens("The 2 pods", pods);
    await sees("troupe-w-dev-1 on dev is draining: 1 session still on it.", pods);
    await sees("build-box-0 on build-box has never reported", pods);
    expect(link("Look at dev", pods)!.getAttribute("href")).toBe("#/pods");
    // A cause with one thing says that thing's own sentence and links where it is fixed.
    expect(said.some((s) => s.includes("heavy asked for 2 pods and has 1."))).toBe(true);
    expect(link("Look at heavy")!.getAttribute("href")).toBe("#/pods");
    expect(said.some((s) => s.includes("1 session an unattended run started is waiting for a person"))).toBe(true);
    expect(link("Runs and review")!.getAttribute("href")).toBe("#/runs");
    expect([...document.querySelectorAll("a")].filter((a) => a.href.includes("/admin"))).toEqual([]);
    // One row per cause, none twice.
    const labels = items().map((i) => i.querySelector(".status")?.textContent ?? "");
    expect(new Set(labels).size).toBe(labels.length);
  });

  it("counts what is running and what was spent in tiles, each number linking to the page that lists it", async () => {
    await signedInAs(fake, PEOPLE.alice);
    unmount = render(<App />).unmount;
    await waitFor(() => tile("Sessions") && items().length > 0, "the tiles");
    await sees("4 active", () => tile("Sessions"));
    await sees("5 asleep · 1 read-only", () => tile("Sessions"));
    expect(tile("Sessions")!.querySelector("a")?.getAttribute("href")).toBe("#/sessions");
    await sees("3 of 5 healthy", () => tile("Pods"));
    await sees("all on their toolkit's current version", () => tile("Pods"));
    expect(tile("Pods")!.querySelector("a")?.getAttribute("href")).toBe("#/pods");
    await sees("473.50", () => tile("Spent this month"));
    expect(tile("Spent this month")!.querySelector("a")?.getAttribute("href")).toBe("#/budgets");
    // The causes, counted, and coloured by the worst of them.
    expect(tile("Needs attention")!.querySelector(".answer")?.textContent).toBe(String(items().length));
    expect(tile("Needs attention")!.classList.contains("denied")).toBe(true);
  });

  it("shows the fleet in one table, a row per profile: its toolkit and whether the pods have it, pods, sessions and teams", async () => {
    await signedInAs(fake, PEOPLE.alice);
    visit("#/overview");
    unmount = render(<App />).unmount;
    await waitFor(() => says("The fleet in one table") && row("build-box"), "the fleet");
    expect([...document.querySelectorAll("table.fleet thead th")].map((th) => th.textContent)).toEqual(["Profile", "Toolkit", "Pods", "Sessions", "Teams"]);
    // A profile is linked to its own page in this console; its toolkit to the channel's.
    expect(link("build-box", row("build-box")!)!.getAttribute("href")).toBe("#/profiles/build-box");
    expect(link("stable v2", row("dev")!)!.getAttribute("href")).toBe("#/bundles/stable");
    await sees("stable v2 · current", () => row("dev"));
    expect(link("canary v1", row("heavy")!)!.getAttribute("href")).toBe("#/bundles/canary");
    // Pods healthy of live, with the profile's state word and what it asked for.
    await sees("1 of 2", () => row("dev"));
    await sees("draining", () => row("dev"));
    await sees("1 of 1", () => row("heavy"));
    await sees("degraded, asked for 2", () => row("heavy"));
    await sees("0 of 1", () => row("build-box"));
    await sees("unknown", () => row("build-box"));
    // Sessions as active against places, teams by their grants.
    await waitFor(() => /\d+ active · \d+ places/.test(row("dev")?.textContent ?? ""), "dev's sessions against its places");
    await sees("core", () => row("dev"));
    await sees("core, design", () => row("ux"));
    await sees("none", () => row("heavy"));
  });

  it("says a profile with no pods and none asked for is idle", async () => {
    const heavy = fake.admin.profiles.find((p) => p.name === "heavy")!;
    heavy.pods = [];
    heavy.replicas = 0;
    await signedInAs(fake, PEOPLE.alice);
    unmount = render(<App />).unmount;
    await waitFor(() => row("heavy")?.querySelectorAll("td")[2]?.textContent === "idle", "heavy idle in the fleet");
  });

  it("says what changed, newest rows of the audit that set something up, each linking to where it is read", async () => {
    await signedInAs(fake, PEOPLE.alice);
    unmount = render(<App />).unmount;
    await waitFor(() => document.querySelectorAll("ul.changes li").length > 0, "what changed");
    const changes = [...document.querySelectorAll<HTMLElement>("ul.changes li")];
    expect(changes.length).toBeLessThanOrEqual(8);
    const grant = changes.find((c) => says("team.grant", c))!;
    expect(grant.textContent).toContain("Alice");
    expect(grant.textContent).toContain("core");
    expect(grant.querySelector("a")?.getAttribute("href")).toBe("#/teams/core/access");
    expect(grant.querySelector("a")?.textContent).toBe("Teams");
    const setting = changes.find((c) => says("setting.put", c))!;
    expect(setting.querySelector("a")?.getAttribute("href")).toBe("#/policy");
    const clients = changes.find((c) => says("clients.put", c))!;
    expect(clients.querySelector("a")?.getAttribute("href")).toBe("#/clients");
    // A read is no change.
    expect(changes.some((c) => says(".read", c))).toBe(false);
    expect(link("Audit")!.getAttribute("href")).toBe("#/audit");
  });

  it("keeps each team's spend against its budget behind a fold", async () => {
    await signedInAs(fake, PEOPLE.alice);
    unmount = render(<App />).unmount;
    const fold = await opens("Spend per team");
    expect(fold.textContent).toContain("Spend per team · 3 teams");
    await sees("over budget");
    expect(link("core")!.getAttribute("href")).toBe("#/teams/core/limits");
  });

  it("shows a team admin their own team's part and nothing of another's", async () => {
    await signedInAs(fake, PEOPLE.bob);
    unmount = render(<App />).unmount;
    await waitFor(() => row("ux"), "the overview, as the design team's admin");
    expect(row("dev")).toBeNull();
    expect(link("core")).toBeNull();
    expect(link("dev")).toBeNull();
    // A team admin is sent to the profile, not the pods.
    expect(tile("Pods")!.querySelector("a")?.getAttribute("href")).toBe("#/profiles");
    // The profile links to its page, which a team admin has too; the teams are theirs.
    expect(link("ux", row("ux")!)!.getAttribute("href")).toBe("#/profiles/ux");
    await sees("design", () => row("ux"));
    await sees("2 asleep · 0 read-only", () => tile("Sessions"));
    await opens("Spend per team");
    expect(link("design")!.getAttribute("href")).toBe("#/teams/design/limits");
  });

  it("says so when nothing needs attention", async () => {
    for (const p of fake.admin.profiles) p.pods = Array.from({ length: p.replicas }, (_, i) => ({ ...p.pods[0]!, pod: `${p.name}-${i}`, healthy: true, draining: false, last_seen_at: "2026-10-13T09:00:00Z" }));
    for (const t of fake.admin.teams.values()) t.budget_micros = 0;
    for (const s of fake.admin.sessions) s.reviewed = true;
    fake.admin.seen.splice(0);
    fake.admin.memoryProposals.splice(0);
    await signedInAs(fake, PEOPLE.alice);
    unmount = render(<App />).unmount;
    await waitFor(() => says("Nothing needs attention"), "the empty list");
    await sees("Nothing is unhealthy, at its ceiling or waiting on a person.");
    expect(tile("Needs attention")!.querySelector(".answer")?.textContent).toBe("0");
    expect(tile("Needs attention")!.classList.contains("denied")).toBe(false);
  });

  // #1137: a team whose calls had no price this period has spent nothing only on paper.
  it("says which team had calls with no price this period, beside its spend", async () => {
    fake.admin.teams.get("core")!.unpriced_calls = 14;
    await signedInAs(fake, PEOPLE.alice);
    unmount = render(<App />).unmount;
    await waitFor(() => items().length > 0, "what needs attention");
    const said = items().find((i) => (i.textContent ?? "").includes("had no price"));
    expect(said?.textContent).toContain("Unpriced calls · 14");
    expect(said?.textContent).toContain("14 calls of core's this period had no price, and its budget counts them as free: set llm.prices on the profile, or let the gateway report the cost.");
    expect(link("Profiles", said)?.getAttribute("href")).toBe("#/profiles");
    expect(items().filter((i) => (i.textContent ?? "").includes("had no price"))).toHaveLength(1);
    await opens("Spend per team");
    await sees("14 calls unpriced");
  });

  // Two teams with unpriced calls are one row with the sum, the teams under it.
  it("sums the calls nobody priced over the teams, as one row", async () => {
    fake.admin.teams.get("core")!.unpriced_calls = 14;
    fake.admin.teams.get("design")!.unpriced_calls = 6;
    await signedInAs(fake, PEOPLE.alice);
    unmount = render(<App />).unmount;
    await waitFor(() => items().some((i) => says("Unpriced calls", i)), "the unpriced row");
    const said = items().find((i) => says("Unpriced calls", i))!;
    expect(said.textContent).toContain("Unpriced calls · 20");
    expect(said.textContent).toContain("20 calls this period had no price and count as free, on 2 teams' sessions");
    await opens("The 2 teams", said);
    await sees("14 calls of core's", said);
    await sees("6 calls of design's", said);
  });

  // #657: the clients the plane last saw behind the recommended version, as one line, and
  // none where there are none.
  it("says how many clients are behind the recommended version, and where to look", async () => {
    await signedInAs(fake, PEOPLE.alice);
    unmount = render(<App />).unmount;
    await waitFor(() => items().length > 0, "what needs attention");
    await sees("3 clients behind the recommended version, 2 of them refused when they next connect.");
    const line = items().find((i) => says("behind the recommended version", i))!;
    expect(line.querySelector("a")?.textContent).toBe("Client versions");
    expect(line.querySelector("a")?.getAttribute("href")).toBe("#/clients");
  });

  // What the operator reports on a profile and nothing else may: a Secret its pods mount
  // that the namespace has no copy of, and no namespace the ingress controller may reach a
  // worker from, which is the cluster's and so one line however many profiles say it.
  it("names a missing Secret per profile, and an unlabelled ingress namespace once, with the line that fixes it", async () => {
    const ingress = {
      type: "IngressNamespaceMissing",
      status: "True",
      reason: "NoNamespaceLabelled",
      message: "no namespace carries troupe.dev/ingress=true, so no ingress controller may reach a worker: kubectl label namespace ingress-nginx troupe.dev/ingress=true",
    };
    for (const p of fake.admin.profiles) p.conditions = [...(p.conditions ?? []), ingress];
    const ux = fake.admin.profiles.find((p) => p.name === "ux")!;
    ux.conditions!.push({
      type: "SecretMissing",
      status: "True",
      reason: "SecretsMissing",
      message: "missing secret(s): llm-key (in troupe-system without troupe.dev/worker-secret=true, which lets the operator copy it to workers: kubectl -n troupe-system label secret llm-key troupe.dev/worker-secret=true)",
    });

    await signedInAs(fake, PEOPLE.alice);
    unmount = render(<App />).unmount;
    await waitFor(() => items().some((i) => says("kubectl label namespace ingress-nginx", i)), "the ingress namespace among what needs attention");
    expect(items().filter((i) => says("troupe.dev/ingress=true", i))).toHaveLength(1);
    const secret = items().find((i) => says("ux: missing secret(s): llm-key", i));
    expect(secret?.textContent).toContain("kubectl -n troupe-system label secret llm-key troupe.dev/worker-secret=true");
    expect(secret?.querySelector("a")?.getAttribute("href")).toBe("#/pods");
  });

  it("says nothing of a condition that does not hold", async () => {
    for (const p of fake.admin.profiles) {
      p.conditions = [
        { type: "SecretMissing", status: "False", reason: "SecretsPresent", message: "every secret the pods mount is in the worker namespace" },
        { type: "IngressNamespaceMissing", status: "False", reason: "Labelled", message: "ingress-nginx carries troupe.dev/ingress=true and runs pods" },
      ];
    }
    await signedInAs(fake, PEOPLE.alice);
    unmount = render(<App />).unmount;
    await waitFor(() => items().length > 0, "what needs attention");
    expect(items().some((i) => says("troupe.dev/ingress=true", i) || says("secret", i))).toBe(false);
  });

  it("has no line about clients when none is behind", async () => {
    fake.admin.seen.splice(0, fake.admin.seen.length, ...fake.admin.seen.filter((s) => s.version === "0.16.0-beta"));
    await signedInAs(fake, PEOPLE.alice);
    unmount = render(<App />).unmount;
    await waitFor(() => items().length > 0, "what needs attention");
    expect(items().some((i) => says("behind the recommended version", i))).toBe(false);
  });
});

// The plane cannot grant itself an OpenBao policy, so what its role lacks is a precondition
// it checks look-only and says, with the lines an OpenBao administrator runs (#765).
describe("the key manager", () => {
  const keyManager = (): HTMLElement | null => document.querySelector<HTMLElement>('section[aria-label="Key manager"]');

  it("lists each grant the plane's OpenBao role holds, behind a fold while all is well", async () => {
    await signedInAs(fake, PEOPLE.alice);
    unmount = render(<App />).unmount;
    await waitFor(() => keyManager(), "the key manager");
    expect(keyManager()!.querySelector(".fold")?.classList.contains("open")).toBe(false);
    await opens("Key manager", keyManager()!);
    await sees("troupe-plane-signing", keyManager);
    await sees("troupe-plane-github (optional)", keyManager);
    expect(keyManager()!.querySelector("pre")).toBeNull();
  });

  it("names a grant it lacks as needing attention, with the lines that grant it, the fold open", async () => {
    const grant = fake.admin.openbao.grants.find((g) => g.id === "plane-signing")!;
    Object.assign(grant, {
      ok: false,
      detail: "The plane's OpenBao role may not make, rotate and sign with the plane's own key.",
      fix: "bao policy write troupe-plane-signing - <<'POLICY'\n...\nPOLICY\nbao write auth/kubernetes/role/troupe-plane token_policies=troupe-plane,troupe-plane-signing\n",
    });
    fake.admin.openbao.ok = false;

    await signedInAs(fake, PEOPLE.alice);
    unmount = render(<App />).unmount;
    await waitFor(() => items().some((i) => says("may not make, rotate and sign", i)), "the missing grant among what needs attention");
    const missing = items().find((i) => says("may not make, rotate and sign", i))!;
    expect(missing.querySelector(".status")?.textContent).toBe("✕ Key manager");
    expect(missing.textContent).toContain("The lines that grant it are below");
    expect(keyManager()!.querySelector(".fold")?.classList.contains("open")).toBe(true);
    await sees("To grant troupe-plane-signing, an OpenBao administrator runs:", keyManager);
    await sees("token_policies=troupe-plane,troupe-plane-signing", keyManager);
  });

  it("is not shown to a team admin, whose overview says nothing of it", async () => {
    await signedInAs(fake, PEOPLE.bob);
    unmount = render(<App />).unmount;
    await waitFor(() => says("The fleet in one table"), "the overview, as a team admin");
    expect(keyManager()).toBeNull();
  });
});
