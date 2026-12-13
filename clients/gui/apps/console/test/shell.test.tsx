// The console's frame: the map by task, Check access and the Overview above its five groups
// with a search over it, who is signed in to which plane, a deep link to every screen, light
// and dark, and the loading, error and empty states a screen goes through.

import { readFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { App } from "../src/App";
import { AREAS, NAV, TOP, navFor, topFor } from "../src/nav";
import { applyMode, storedMode } from "../src/theme";
import { exampleAdmin } from "../../../packages/client/test/support/admin.js";
import type { FakeAdmin } from "../../../packages/client/test/support/admin.js";
import { PEOPLE, button, freshBrowser, link, render, says, sees, signedInAs, startFake, type, visit, waitFor } from "./support";
import type { FakeDeployment } from "./support";

let fake: FakeDeployment | null = null;
let unmount: (() => void) | null = null;

beforeEach(() => {
  freshBrowser();
});

afterEach(async () => {
  unmount?.();
  unmount = null;
  await fake?.stop();
  fake = null;
});

// Its own open, not support's: each test starts the deployment, with the organisation it needs, and waits for the rail.
async function open(as: { subject: string; name: string } = PEOPLE.alice, admin?: FakeAdmin): Promise<FakeDeployment> {
  fake = await startFake(admin);
  await signedInAs(fake, as);
  unmount = render(<App />).unmount;
  await waitFor(() => document.querySelector("nav.rail"), "the console");
  return fake;
}

const rail = (): HTMLElement => document.querySelector<HTMLElement>("nav.rail")!;
const heading = (): string => document.querySelector("h1")?.textContent ?? "";

describe("the shell", () => {
  // #1570: the map by the administrator's task, Check access and the Overview above it.
  it("puts Check access and the Overview above the groups, then Look up, Set up, Run, Oversee and Govern, and says who is signed in to which plane", async () => {
    await open();
    const groups = [...rail().querySelectorAll(".group > .screen")].map((g) => g.textContent);
    expect(groups).toEqual(["Look up", "Set up", "Run", "Oversee", "Govern"]);
    expect([...rail().querySelectorAll(".top-slot a")].map((a) => a.textContent)).toEqual(["Check access", "Overview"]);
    expect(link("Check access", rail())!.classList.contains("ask"), "the question is a button; the Overview an entry").toBe(true);
    expect(link("Overview", rail())!.classList.contains("ask")).toBe(false);
    // Every entry of every group, in the issue's order.
    const entries = [...rail().querySelectorAll(".group a")].map((a) => a.textContent);
    expect(entries).toEqual([
      "Sessions",
      "Teams",
      "Identity",
      "Profiles",
      "Toolkits",
      "Integrations",
      "Triggers",
      "Pods",
      "Provisioners and hosts",
      "Budgets",
      "Connections",
      "Artifacts",
      "Memory",
      "Runs and review",
      "Feedback",
      "Sign-in",
      "Policy and settings",
      "Client versions",
      "Organisation",
      "News",
      "Audit",
    ]);
    await sees("Alice", rail());
    await sees("alice@example.com", rail());
    await sees("platform admin", rail());
    await sees(`fake · ${new URL(fake!.plane.baseUrl).host}`, rail());
    // It opens on the Overview.
    await waitFor(() => heading() === "Overview", "the Overview");
    expect(link("Overview", rail())!.getAttribute("aria-current")).toBe("page");
  });

  it("says in one sentence what every entry holds, as its tooltip", async () => {
    await open();
    for (const a of rail().querySelectorAll<HTMLAnchorElement>(".top-slot a, .group a")) {
      expect(a.title, `${a.textContent} has no sentence`).toMatch(/\S.*\.$/);
    }
    // The map says it of every area, shown or not.
    for (const area of AREAS) expect(area.about, area.id).toMatch(/\S.*\.$/);
    expect(new Set(AREAS.map((a) => a.id)).size).toBe(AREAS.length);
  });

  it("narrows the map to the entries the search names, says so when none is, and clears on Escape", async () => {
    await open();
    const find = rail().querySelector<HTMLInputElement>("input.find")!;
    expect(find.getAttribute("aria-label")).toBe("Find a page by its name or what it holds");
    type(find, "aud");
    await waitFor(() => [...rail().querySelectorAll(".group a")].length === 1, "one entry left");
    expect([...rail().querySelectorAll(".group > .screen")].map((g) => g.textContent)).toEqual(["Govern"]);
    await waitFor(() => link("Audit", rail()), "Audit, the one entry");
    expect(rail().querySelector(".top-slot")).toBeNull();
    // By what an entry holds as well as its name: a toolkit is where MCP servers are published.
    type(find, "mcp servers");
    await waitFor(() => link("Toolkits", rail()) && !link("Audit", rail()), "the entries whose sentence names MCP servers");
    type(find, "no such page");
    await waitFor(() => says("No page is named that.", rail()), "the empty answer");
    expect(rail().querySelectorAll(".group a")).toHaveLength(0);
    find.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
    await waitFor(() => [...rail().querySelectorAll(".group a")].length === 21, "the whole map again");
    expect(find.value).toBe("");
  });

  it("shows a team admin the areas their role has, in the same order, and nothing of the platform's", async () => {
    await open(PEOPLE.bob);
    expect([...rail().querySelectorAll(".top-slot a")].map((a) => a.textContent)).toEqual(["Check access", "Overview"]);
    expect([...rail().querySelectorAll(".group a")].map((a) => a.textContent)).toEqual(
      navFor("team_admin").flatMap((g) => g.areas.map((a) => a.label)),
    );
    for (const hidden of ["Pods", "Provisioners and hosts", "Connections", "Sign-in", "News"]) expect(link(hidden, rail()), hidden).toBeNull();
    expect(topFor("member")).toEqual([]);
    expect(navFor("member").flatMap((g) => g.areas.map((a) => a.id))).toEqual(["sessions", "artifacts", "memory", "clients"]);
  });

  it("resolves every area's address to its own screen, so a renamed group moves no link", async () => {
    await open();
    for (const area of [...TOP, ...NAV.flatMap((g) => g.areas)]) {
      visit(`#/${area.id}`);
      await waitFor(() => heading() === area.label && link(area.label, rail())?.getAttribute("aria-current") === "page", `${area.label} at #/${area.id}`);
      expect(says("There is no such page")).toBe(false);
    }
  });

  it("folds the map behind one button at a narrow width, and folds it again once an area is chosen", async () => {
    await open();
    const menu = button("Menu", rail())!;
    expect(menu.getAttribute("aria-expanded")).toBe("false");
    expect(menu.getAttribute("aria-controls")).toBe("console-map");
    expect(document.getElementById("console-map")).not.toBeNull();
    menu.click();
    await waitFor(() => rail().classList.contains("open") && button("Close", rail())?.getAttribute("aria-expanded") === "true", "the map unfolded");
    link("Sessions", rail())!.click();
    await waitFor(() => heading() === "Sessions" && !rail().classList.contains("open"), "the map folded again on the chosen area");
    // Folded only where the stylesheet says the screen is narrow.
    const css = readFileSync(resolve(dirname(fileURLToPath(import.meta.url)), "../src/styles.css"), "utf8");
    const narrow = css.slice(css.indexOf("@media (max-width: 760px)"));
    expect(narrow).toMatch(/\.rail \.map\s*\{[^}]*display:\s*none/);
    expect(narrow).toMatch(/\.rail\.open \.map\s*\{[^}]*display:\s*flex/);
    expect(css.slice(0, css.indexOf("@media (max-width: 760px)"))).toMatch(/\.rail \.menu\s*\{[^}]*display:\s*none/);
  });

  it("opens Memory, Oversee's second area, and points at no other console", async () => {
    await open();
    link("Memory", rail())!.click();
    await waitFor(() => heading() === "Memory", "the area");
    await sees("The organisation's memory");
    // The plane's pages under /admin are its break-glass page: nothing here leads there.
    expect([...document.querySelectorAll("a")].filter((a) => a.href.includes("/admin"))).toEqual([]);
  });

  // Every area of the map has a screen, so an address that names none opens where the role
  // starts, and no page says that one is missing.
  it("opens where the role starts at an address that names no page", async () => {
    visit("#/no-such-area");
    await open();
    await waitFor(() => heading() === "Overview", "the Overview instead");
    expect(says("There is no such page")).toBe(false);
    expect(document.querySelector(".banner.refused"), "an address naming no page is not one refused for the role").toBeNull();
  });

  it("opens straight at a deep link, a team's tab included, and keeps it across a reload", async () => {
    visit("#/teams/core/limits");
    await open();
    await waitFor(() => heading() === "core" && says("Every limit says what is in force"), "core's limits");
    unmount!();
    unmount = render(<App />).unmount;
    await waitFor(() => heading() === "core" && says("Every limit says what is in force"), "core's limits again");
  });

  it("does not open an area by its address for a role it is hidden from", async () => {
    visit("#/hosts");
    await open(PEOPLE.bob);
    await waitFor(() => heading() === "Overview", "the Overview instead");
  });

  it("switches between light and dark, and the choice outlives a reload", async () => {
    await open();
    const mode = () => document.documentElement.getAttribute("data-mode");
    // jsdom has no system preference, which reads as dark, so the switch offers light.
    button("Light", rail())!.click();
    await waitFor(() => mode() === "light", "light");
    expect(storedMode()).toBe("light");
    button("Dark", rail())!.click();
    await waitFor(() => mode() === "dark", "dark");
    // What `main.tsx` does before the first paint of the next load.
    document.documentElement.removeAttribute("data-mode");
    applyMode(storedMode());
    expect(mode()).toBe("dark");
  });

  it("shows a screen loading, then failing with the plane's words and a retry, then its answer", async () => {
    const admin = exampleAdmin();
    admin.holdMs = 400;
    admin.failing.set("admin.clients.get", { code: -32603, message: "internal_error", data: { reason: "the policy table is unreadable" } });
    visit("#/clients");
    await open(PEOPLE.alice, admin);
    await waitFor(() => says("Loading the version policy"), "the loading state");
    await waitFor(() => says("Could not load the version policy"), "the error state");
    await sees("the policy table is unreadable");
    admin.failing.clear();
    button("Try again")!.click();
    await waitFor(() => says("The terminal") && says("0.14.0-beta"), "the policy");
  });
});
