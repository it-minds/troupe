// The fake daemon's schedules on this computer (troupe #1282): the table `schedule.list`,
// `.put`, `.set`, `.remove` and `.run` read and change, with the daemon's refusals, and
// whether the daemon starts at login, which `daemon.login.set` turns on. A run seeds a
// session the caller makes, marked as the schedule's, and is written its last run at once.

export interface FakeSchedule {
  name: string;
  cron: string;
  workspace: string;
  agent: string | null;
  prompt: string;
  allow: string[];
  budget_micros: number;
  max_turns: number;
  enabled: boolean;
  created_at: string;
  next_at: string | null;
  last_run: { at: string; session_id: string | null; ended: string; detail: string | null } | null;
  last_skip: { at: string; reason: string; session_id: string | null } | null;
}

type Answer = { result: unknown } | { error: { code: number; message: string; data?: Record<string, unknown> } };

const NAME = /^[a-z0-9](?:[a-z0-9-]{0,62}[a-z0-9])?$/;

function refused(field: string, reason: string): Answer {
  return { error: { code: -32602, message: "invalid_params", data: { field, reason } } };
}

function notFound(name: string): Answer {
  return { error: { code: -32004, message: "not_found", data: { kind: "schedule", name, reason: `there is no schedule named ${name}` } } };
}

/** The next whole minute matching a plain `M H * * *` cron, or one a day ahead for any other. */
function nextAt(cron: string, now = new Date()): string {
  const [m, h] = cron.split(/\s+/).map(Number);
  const at = new Date(Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), now.getUTCDate(), Number.isInteger(h) ? h! : 7, Number.isInteger(m) ? m! : 0));
  if (at.getTime() <= now.getTime()) at.setUTCDate(at.getUTCDate() + 1);
  return at.toISOString().replace(".000Z", "Z");
}

export class FakeSchedules {
  readonly rows: FakeSchedule[] = [];
  atLogin = false;

  /** A schedule as if put earlier. */
  seed(row: Partial<FakeSchedule> & { name: string }): FakeSchedule {
    const cron = row.cron ?? "0 7 * * 1-5";
    const made: FakeSchedule = {
      cron,
      workspace: "/home/ada/repo",
      agent: null,
      prompt: "Say what changed overnight.",
      allow: [],
      budget_micros: 1_000_000,
      max_turns: 40,
      enabled: true,
      created_at: "2026-12-01T09:00:00Z",
      next_at: row.enabled === false ? null : nextAt(cron),
      last_run: null,
      last_skip: null,
      ...row,
    };
    this.rows.push(made);
    return made;
  }

  /** Answers one of the six; `start` makes a run's session and gives its id. */
  call(method: string, params: Record<string, unknown>, start: (s: FakeSchedule) => string): Answer {
    const name = String(params["name"] ?? "");
    const found = this.rows.find((r) => r.name === name);
    switch (method) {
      case "schedule.list":
        return { result: { schedules: this.rows, at_login: this.atLogin } };
      case "schedule.put": {
        if (!NAME.test(name)) return refused("name", `${JSON.stringify(name)} is not a name: lower-case letters, digits and hyphens`);
        const cron = String(params["cron"] ?? found?.cron ?? "");
        if (cron.trim().split(/\s+/).length !== 5) return refused("cron", `${JSON.stringify(cron)} is not a schedule: five fields, UTC`);
        const workspace = String(params["workspace"] ?? found?.workspace ?? "");
        if (!workspace.startsWith("/")) return refused("workspace", `${JSON.stringify(workspace)} is not a folder on this computer`);
        const fields = {
          cron,
          workspace,
          prompt: String(params["prompt"] ?? found?.prompt ?? ""),
          agent: typeof params["agent"] === "string" ? params["agent"] : (found?.agent ?? null),
          allow: Array.isArray(params["allow"]) ? params["allow"].map(String) : (found?.allow ?? []),
          budget_micros: typeof params["budget_micros"] === "number" ? params["budget_micros"] : (found?.budget_micros ?? 1_000_000),
          max_turns: typeof params["max_turns"] === "number" ? params["max_turns"] : (found?.max_turns ?? 40),
        };
        if (found) {
          Object.assign(found, fields, { next_at: found.enabled ? nextAt(cron) : null });
          return { result: { schedule: found, created: false } };
        }
        return { result: { schedule: this.seed({ name, ...fields, created_at: new Date().toISOString() }), created: true } };
      }
      case "schedule.set":
        if (!found) return notFound(name);
        found.enabled = params["enabled"] === true;
        found.next_at = found.enabled ? nextAt(found.cron) : null;
        return { result: { schedule: found } };
      case "schedule.remove":
        if (!found) return notFound(name);
        this.rows.splice(this.rows.indexOf(found), 1);
        return { result: { name, removed: true } };
      case "schedule.run": {
        if (!found) return notFound(name);
        const sessionId = start(found);
        found.last_run = { at: new Date().toISOString().replace(/\.\d{3}Z$/, "Z"), session_id: sessionId, ended: "done", detail: null };
        return { result: { name, outcome: "started", session_id: sessionId } };
      }
      case "daemon.login.set":
        this.atLogin = params["at_login"] === true;
        return { result: { enabled: this.atLogin } };
      default:
        return { error: { code: -32601, message: "method_not_found", data: { method } } };
    }
  }
}
