// Feedback as the plane keeps it (`Troupe.Plane.Feedback`): what people sent, general or
// about a session, and what an administrator made of it. One store for the fake plane's
// `me.feedback.send` and the fake admin's `admin.feedback.*`, so a report sent from the
// desktop app's fake is the row the console's fake lists.

import { randomUUID } from "node:crypto";

export interface FakeFeedbackRow {
  id: string;
  team: string | null;
  person: string;
  person_name: string | null;
  kind: "general" | "session";
  session_id: string | null;
  seq: number | null;
  session_erased: boolean;
  text: string;
  facts: Record<string, string>;
  state: "new" | "read" | "raised" | "closed";
  issue_url: string | null;
  handled_by: string | null;
  handled_at: string | null;
  at: string;
}

type Refused = { refused: { field: string; reason: string } };

const KINDS = ["general", "session"];
const STATES = ["new", "read", "raised", "closed"];
const FACTS = ["client", "client_version", "plane_version", "profile", "model"];

/** An issue's address on GitHub, as its page has it, without a regular expression over what was pasted. */
function issueAddress(url: unknown): string | null {
  if (typeof url !== "string" || url.length > 300) return null;
  let parsed: URL;
  try {
    parsed = new URL(url.trim());
  } catch {
    return null;
  }
  if (parsed.protocol !== "https:" || parsed.host !== "github.com" || parsed.search !== "" || parsed.hash !== "") return null;
  const parts = parsed.pathname.split("/");
  const [, owner, repo, issues, number] = parts;
  if (parts.length !== 5 || !owner || !repo || issues !== "issues" || !number || !/^[0-9]{1,9}$/.test(number) || Number(number) <= 0) return null;
  return `https://github.com/${owner}/${repo}/issues/${Number(number)}`;
}

export class FakeFeedback {
  readonly rows: FakeFeedbackRow[] = [];
  /** People's names, by subject. */
  names: Record<string, string> = {};
  /** Told of a row raised or closed, as the plane tells the person who sent it. */
  onTold: (subject: string, payload: Record<string, unknown>) => void = () => undefined;

  /** Put a row there as it stands, for a test or a rig: no checks, nobody told. */
  seed(fields: Partial<FakeFeedbackRow> & { text: string }): FakeFeedbackRow {
    const row: FakeFeedbackRow = {
      id: randomUUID(),
      team: "core",
      person: "bob@example.com",
      person_name: null,
      kind: "general",
      session_id: null,
      seq: null,
      session_erased: false,
      facts: {},
      state: "new",
      issue_url: null,
      handled_by: null,
      handled_at: null,
      at: new Date().toISOString(),
      ...fields,
    };
    this.rows.push(row);
    return row;
  }

  /** What `me.feedback.send` keeps, `about` the session's team and whether it is sensitive, or the team of general feedback. */
  submit(subject: string, params: Record<string, unknown>, about: { team: string | null; sensitive: boolean }): FakeFeedbackRow | Refused {
    const kind = params["kind"];
    if (typeof kind !== "string" || !KINDS.includes(kind)) return { refused: { field: "kind", reason: `is one of ${KINDS.join(", ")}` } };
    const text = typeof params["text"] === "string" ? params["text"].trim() : null;
    if (text === null) return { refused: { field: "text", reason: "is a string" } };
    if (text === "") return { refused: { field: "text", reason: "is not empty" } };
    if (new TextEncoder().encode(text).length > 8000) return { refused: { field: "text", reason: "is at most 8000 bytes" } };
    const facts: Record<string, string> = {};
    const sent = params["facts"];
    if (sent !== undefined && sent !== null) {
      if (typeof sent !== "object" || Array.isArray(sent)) return { refused: { field: "facts", reason: `is an object of ${FACTS.join(", ")}` } };
      for (const [key, value] of Object.entries(sent as Record<string, unknown>)) {
        if (!FACTS.includes(key)) return { refused: { field: "facts", reason: `${key} is not one of ${FACTS.join(", ")}` } };
        if (typeof value !== "string") return { refused: { field: "facts", reason: `${key} is a string` } };
        facts[key] = value.trim();
      }
    }
    const seq = params["seq"];
    if (seq !== undefined && seq !== null && !(typeof seq === "number" && Number.isInteger(seq) && seq >= 0)) return { refused: { field: "seq", reason: "is the turn's sequence number, a whole number" } };
    return this.seed({
      team: about.team,
      person: subject,
      person_name: this.names[subject] ?? null,
      kind: kind as FakeFeedbackRow["kind"],
      session_id: kind === "session" ? (params["session_id"] as string) : null,
      seq: kind === "session" && !about.sensitive && typeof seq === "number" ? seq : null,
      text,
      facts: about.sensitive ? {} : facts,
    });
  }

  /** What `admin.feedback.list` answers, of the teams `scope` names (`all` for every row). */
  list(scope: "all" | string[], filters: Record<string, unknown>): { feedback: FakeFeedbackRow[]; kinds: string[]; states: string[] } | Refused {
    for (const [key, allowed] of [
      ["kind", KINDS],
      ["state", STATES],
    ] as const) {
      const v = filters[key];
      if (v !== undefined && v !== null && v !== "" && !(allowed as readonly string[]).includes(v as string)) return { refused: { field: key, reason: `is one of ${allowed.join(", ")}` } };
    }
    const rows = this.rows
      .filter((r) => scope === "all" || (r.team !== null && scope.includes(r.team)))
      .filter((r) => !filters["team"] || r.team === filters["team"])
      .filter((r) => !filters["kind"] || r.kind === filters["kind"])
      .filter((r) => !filters["state"] || r.state === filters["state"])
      .sort((a, b) => Number(b.state === "new") - Number(a.state === "new") || b.at.localeCompare(a.at));
    return { feedback: rows.map((r) => ({ ...r })), kinds: KINDS, states: STATES };
  }

  find(scope: "all" | string[], id: unknown): FakeFeedbackRow | null {
    const row = this.rows.find((r) => r.id === id);
    return row && (scope === "all" || (row.team !== null && scope.includes(row.team))) ? row : null;
  }

  /** Mark a row read, closed or raised with the issue's address; the row before, and after. */
  mark(row: FakeFeedbackRow, state: unknown, subject: string, url?: unknown): { before: FakeFeedbackRow; row: FakeFeedbackRow } | Refused {
    const before = { ...row };
    if (state === "raised") {
      const address = issueAddress(url);
      if (!address) return { refused: { field: "issue_url", reason: "is an issue's address on GitHub, https://github.com/<owner>/<repo>/issues/<number>" } };
      if (row.state === "raised" && row.issue_url === address) return { before, row };
      Object.assign(row, { state: "raised", issue_url: address });
    } else if (state === "read" || state === "closed") {
      if (row.state === state) return { before, row };
      row.state = state;
    } else {
      return { refused: { field: "state", reason: "is read or closed" } };
    }
    row.handled_by = subject;
    row.handled_at = new Date().toISOString();
    if (row.state === "raised" || row.state === "closed") {
      this.onTold(row.person, {
        id: `feedback:${row.id}:${row.state}`,
        event: "feedback",
        session_id: row.session_id,
        team: row.team,
        trigger: null,
        state: row.state,
        reason: null,
        link: row.state === "raised" ? row.issue_url : null,
        at: row.handled_at,
      });
    }
    return { before, row };
  }
}
