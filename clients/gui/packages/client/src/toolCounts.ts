// The tools a session's agents called and the skills they read, with how many times
// (troupe #1380). The harness folds them into each checkpoint's facts (`tools` and
// `skills`, shape `session/2`), and the `tool_call_completed` events after it fold on top
// here as they fold there (`Troupe.Session.Checkpoint`), so a view says the session's
// numbers whatever point it attached from, and two views say the same.

import { countWords } from "./words.js";

/** One tool's calls, and how many of them failed. */
export interface ToolCount {
  calls: number;
  failed: number;
}

export interface ToolCounts {
  /** By the name the call gave: a built-in's, `mcp.<server>.<tool>`, a client's own. */
  tools: Readonly<Record<string, ToolCount>>;
  /** By the name of the skill the `skill` tool read. */
  skills: Readonly<Record<string, number>>;
  /**
   * The seq counting began after, where the view opened from a checkpoint that counted no
   * calls (one a server before the counts wrote); undefined when the counts are the whole
   * session's.
   */
  after?: number;
}

/** A session with no call yet. */
export const noCalls: ToolCounts = { tools: {}, skills: {} };

const obj = (v: unknown): Record<string, unknown> | undefined => (v && typeof v === "object" && !Array.isArray(v) ? (v as Record<string, unknown>) : undefined);
const count = (v: unknown): number => (typeof v === "number" && Number.isInteger(v) && v > 0 ? v : 0);

/**
 * Whether a call that ended failed: it did not run or did not finish (`ok` false, or a
 * command its timeout killed). One the harness closed itself (`closed`: a cancel, a
 * restart) is a call and no failure.
 */
export function callFailed(data: Record<string, unknown>): boolean {
  if (data["timed_out"] === true) return true;
  if (typeof data["closed"] === "string" && data["closed"] !== "") return false;
  return data["ok"] === false;
}

/**
 * One `tool_call_completed` counted: its tool's calls, a failure where it failed, and the
 * skill it read where it names one. Every agent's call counts, a subagent's too, once, when
 * it ends: a call a restart runs again starts twice and ends once.
 */
export function countCall(counts: ToolCounts, data: Record<string, unknown>): ToolCounts {
  const name = data["name"];
  if (typeof name !== "string" || name === "") return counts;
  const was = counts.tools[name];
  const tool = { calls: (was?.calls ?? 0) + 1, failed: (was?.failed ?? 0) + (callFailed(data) ? 1 : 0) };
  const skill = data["skill"];
  const skills = typeof skill === "string" && skill !== "" ? { ...counts.skills, [skill]: (counts.skills[skill] ?? 0) + 1 } : counts.skills;
  return { ...counts, tools: { ...counts.tools, [name]: tool }, skills };
}

/** The counts a checkpoint's facts carry, or undefined where they carry none. */
export function countsOf(facts: Record<string, unknown>): ToolCounts | undefined {
  const tools = obj(facts["tools"]);
  const skills = obj(facts["skills"]);
  if (!tools || !skills) return undefined;
  const byTool: Record<string, ToolCount> = {};
  for (const [name, raw] of Object.entries(tools)) {
    const t = obj(raw);
    if (t && count(t["calls"]) > 0) byTool[name] = { calls: count(t["calls"]), failed: count(t["failed"]) };
  }
  const bySkill: Record<string, number> = {};
  for (const [name, n] of Object.entries(skills)) if (count(n) > 0) bySkill[name] = count(n);
  return { tools: byTool, skills: bySkill };
}

/**
 * A tool rule in force in a session, as the Tools pane shows it beside the tool it names: a
 * pod's from `profile.get`'s `tools.rules`, a local session's from `config.get`'s
 * `permissions`. `from` is whose it is in words where it is not the source the pane names
 * once above its table, else null; `ignored` why it does not apply, else null.
 */
export interface ToolRule {
  tool: string;
  pattern: string | null;
  access: string;
  from: string | null;
  ignored: string | null;
}

/** A row of the list: the name as shown under its heading, its counts, and the rules that name it. */
export interface ToolRow {
  /** The name the call gave, or for a rule's row with no call, the tool the rule names. */
  name: string;
  /** What the row says: an MCP tool's own name under its server's heading, else the name. */
  label: string;
  calls: number;
  failed: number;
  rules: ToolRule[];
}

/** The tools no MCP server offers (`server` null), or one server's. */
export interface ToolGroup {
  server: string | null;
  calls: number;
  rows: ToolRow[];
}

const byCount = <T extends { calls: number }>(rows: T[], name: (r: T) => string): T[] =>
  rows.sort((a, b) => b.calls - a.calls || name(a).localeCompare(name(b)));

/** The MCP server a tool name is one of, as the harness says it (`mcp.<server>.<tool>`), or null. */
export function mcpServerOf(name: string): string | null {
  const m = /^mcp\.([^.]+)\.(.+)$/.exec(name);
  return m ? m[1]! : null;
}

/** `*` any characters, everything else itself. */
const glob = (pattern: string, text: string): boolean =>
  new RegExp(`^${pattern.split("*").map((part) => part.replace(/[.+?^${}()|[\]\\]/g, "\\$&")).join(".*")}$`).test(text);

/**
 * Whether a rule names the tool a call gave, as the rules are written: a built-in by its
 * name whatever its pattern; an MCP tool (`mcp.<server>.<tool>`) by `mcp` alone, its
 * server's name alone, or `server.tool` with `*` a wildcard. Which of several rules decides
 * a call is the harness's to say; a row lists each rule that names its tool.
 */
export function ruleNames(rule: Pick<ToolRule, "tool" | "pattern">, name: string): boolean {
  const server = mcpServerOf(name);
  if (server === null) return rule.tool === name;
  if (rule.tool !== "mcp") return false;
  if (rule.pattern === null || rule.pattern === server) return true;
  return glob(rule.pattern, name.slice("mcp.".length));
}

/** The row a rule stands on where no call named its tool: the tool alone, an MCP rule under its server. */
function ruleRow(rule: ToolRule): { name: string; server: string | null; label: string } {
  if (rule.tool !== "mcp" || rule.pattern === null) return { name: rule.tool, server: null, label: rule.tool };
  const dot = rule.pattern.indexOf(".");
  const server = dot < 0 ? rule.pattern : rule.pattern.slice(0, dot);
  return { name: `mcp.${rule.pattern}`, server, label: dot < 0 ? "every tool" : rule.pattern.slice(dot + 1) };
}

/**
 * The tools as a list shows them: the ones no MCP server offers first, then each server's
 * under its name, the servers by their calls; in each, most calls first, then by name. Each
 * row carries the rules that name its tool; a rule whose tool nobody called stands on a row
 * of its own at no calls, so a refused tool shows beside the ones used.
 */
export function toolGroups(counts: ToolCounts, rules: readonly ToolRule[] = []): ToolGroup[] {
  const groups = new Map<string | null, ToolRow[]>();
  const add = (server: string | null, row: ToolRow): void => void groups.set(server, [...(groups.get(server) ?? []), row]);
  const placed = new Set<ToolRule>();
  for (const [name, c] of Object.entries(counts.tools)) {
    const server = mcpServerOf(name);
    const label = server === null ? name : name.slice(`mcp.${server}.`.length);
    const named = rules.filter((r) => ruleNames(r, name));
    named.forEach((r) => placed.add(r));
    add(server, { name, label, calls: c.calls, failed: c.failed, rules: named });
  }
  const unused = new Map<string, { server: string | null; label: string; rules: ToolRule[] }>();
  for (const rule of rules) {
    if (placed.has(rule)) continue;
    const { name, server, label } = ruleRow(rule);
    const was = unused.get(name);
    unused.set(name, { server, label, rules: [...(was?.rules ?? []), rule] });
  }
  for (const [name, r] of unused) add(r.server, { name, label: r.label, calls: 0, failed: 0, rules: r.rules });
  const all = [...groups].map(([server, rows]) => ({ server, calls: rows.reduce((n, r) => n + r.calls, 0), rows: byCount(rows, (r) => r.name) }));
  const own = all.filter((g) => g.server === null);
  return [...own, ...byCount(all.filter((g) => g.server !== null), (g) => g.server ?? "")];
}

/** The skills read, most first, then by name. */
export function skillRows(counts: ToolCounts): Array<{ name: string; calls: number }> {
  return byCount(
    Object.entries(counts.skills).map(([name, calls]) => ({ name, calls })),
    (r) => r.name,
  );
}

/** What a row says of its counts: "41 calls", "41 calls · 2 failed". */
export function callWords(c: { calls: number; failed?: number }): string {
  const calls = countWords(c.calls, "call");
  return c.failed ? `${calls} · ${c.failed} failed` : calls;
}

/** What the list says of what it counts. */
export function countedWords(counts: ToolCounts): string {
  return counts.after === undefined
    ? "Every call in this session since it started, its subagents' too."
    : "Counted since this session was last summarised: the server it ran on then counted no calls before that.";
}
