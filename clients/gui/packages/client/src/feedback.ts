// Feedback: what a person tells the people who run their plane, from the app they have
// open, general or about the session they are in (`me.feedback.send`), where the plane's
// `initialize` says `feedback`. The plane keeps it; the console lists it for the team's
// administrators and the platform's (`admin.feedback.*`), who may raise it as an issue they
// open themselves, in their own browser, from a prefilled link built here. The plane sends
// nothing to GitHub and holds no credential for it.

import { planeCapabilities } from "./lifespan.js";
import type { PlaneAsker } from "./lifespan.js";

export type FeedbackKind = "general" | "session";
export type FeedbackState = "new" | "read" | "raised" | "closed";

/** What a client fills in beside the person's words: every one a string, any left out. */
export interface FeedbackFacts {
  client?: string;
  client_version?: string;
  plane_version?: string;
  /** A session's, for a session report. */
  profile?: string;
  model?: string;
}

/** What a person sends. A session report names the session and the turn it was sent from. */
export interface FeedbackSent {
  kind: FeedbackKind;
  text: string;
  facts: FeedbackFacts;
  session_id?: string;
  seq?: number;
  /** For general feedback from a person in several teams: which one it is for. */
  team?: string;
}

/** A row as an administrator reads it. */
export interface FeedbackRow {
  id: string;
  team: string | null;
  person: string;
  person_name: string | null;
  kind: FeedbackKind;
  session_id: string | null;
  seq: number | null;
  /** The session the row names is erased, or being erased; the row stays. */
  session_erased: boolean;
  text: string;
  facts: FeedbackFacts;
  state: FeedbackState;
  issue_url: string | null;
  handled_by: string | null;
  handled_at: string | null;
  at: string;
}

/** What `admin.feedback.list` answers. */
export interface FeedbackListing {
  feedback: FeedbackRow[];
  kinds: FeedbackKind[];
  states: FeedbackState[];
  teams: string[];
}

/** What the filters of `admin.feedback.list` take; each left out is any. */
export interface FeedbackFilters {
  team?: string;
  kind?: FeedbackKind;
  state?: FeedbackState;
}

/** Whether the plane takes feedback, from its `initialize`'s capabilities. */
export function knowsFeedback(capabilities: Record<string, unknown> | null | undefined): boolean {
  return capabilities?.["feedback"] === true;
}

/** Whether the plane takes feedback, asked once a sign-in. */
export function planeKnowsFeedback(auth: PlaneAsker): Promise<boolean> {
  return planeCapabilities(auth).then(knowsFeedback);
}

/** The most the plane keeps of a person's words, in bytes. */
export const FEEDBACK_TEXT_LIMIT = 8000;

/**
 * The facts as the plane takes them: blank ones left out, and for a sensitive session none,
 * since such a report carries the session's id and the words alone.
 */
export function feedbackFacts(facts: FeedbackFacts, sensitive = false): FeedbackFacts {
  if (sensitive) return {};
  const kept: FeedbackFacts = {};
  for (const [key, value] of Object.entries(facts) as [keyof FeedbackFacts, string | undefined][]) {
    if (typeof value === "string" && value.trim() !== "") kept[key] = value.trim();
  }
  return kept;
}

/** Send feedback; the row's id and state. A sensitive session's report sends no facts and no turn. */
export function sendFeedback(auth: PlaneAsker, sent: FeedbackSent, sensitive = false): Promise<{ id: string; kind: FeedbackKind; state: FeedbackState }> {
  const params: Record<string, unknown> = { kind: sent.kind, text: sent.text.trim(), facts: feedbackFacts(sent.facts, sensitive) };
  if (sent.kind === "session" && sent.session_id) {
    params["session_id"] = sent.session_id;
    if (!sensitive && typeof sent.seq === "number") params["seq"] = sent.seq;
  }
  if (sent.team) params["team"] = sent.team;
  return auth.rpc<{ feedback: { id: string; kind: FeedbackKind; state: FeedbackState } }>("me.feedback.send", params).then((a) => a.feedback);
}

/**
 * The longest new-issue link this builds, in characters. GitHub answers a longer address
 * with an error page (it refuses a request line past about 8 KB), and some browsers cut
 * one before that, so a link past this carries the title and labels and the body is
 * copied by hand instead.
 */
export const ISSUE_LINK_LIMIT = 8000;

/** What goes into an issue: a title, a body in Markdown, and the labels to put on it. */
export interface IssueDraft {
  title: string;
  body: string;
  labels: string[];
}

/**
 * A prefilled new-issue link on `repository` (`https://github.com/<owner>/<repo>`): `title`,
 * `body` and `labels` as query parameters, each encoded. `bodyInLink` is false where the
 * link would be longer than `ISSUE_LINK_LIMIT` with the body in it: then it carries the
 * title and labels alone, and the body is to be copied and pasted.
 */
export function issueLink(repository: string, draft: IssueDraft): { url: string; bodyInLink: boolean } {
  const base = `${repository.endsWith("/") ? repository.slice(0, -1) : repository}/issues/new`;
  const labels = draft.labels.map((l) => l.trim()).filter((l) => l !== "");
  const query = (withBody: boolean): string => {
    const parts = [`title=${encodeURIComponent(draft.title.trim())}`];
    if (withBody) parts.push(`body=${encodeURIComponent(draft.body)}`);
    if (labels.length > 0) parts.push(`labels=${encodeURIComponent(labels.join(","))}`);
    return `${base}?${parts.join("&")}`;
  };
  const full = query(true);
  return full.length <= ISSUE_LINK_LIMIT ? { url: full, bodyInLink: true } : { url: query(false), bodyInLink: false };
}

const FACT_WORDS: [keyof FeedbackFacts, string][] = [
  ["client", "Client"],
  ["client_version", "Client version"],
  ["plane_version", "Plane version"],
  ["profile", "Profile"],
  ["model", "Model"],
];

/** The fact sheet as lines, `Client: desktop`, in a fixed order; none for an empty sheet. */
export function factLines(facts: FeedbackFacts): string[] {
  return FACT_WORDS.flatMap(([key, word]) => (facts[key] ? [`${word}: ${facts[key]}`] : []));
}

/**
 * A first draft of the issue from a row: a title from the first line of the person's
 * words, and a body with the headings an issue here has, their words quoted, and the fact
 * sheet. The administrator edits it before anything leaves; nothing in it names the
 * person or the team.
 */
export function issueDraft(row: Pick<FeedbackRow, "kind" | "text" | "facts" | "seq">): IssueDraft {
  const first = row.text.split("\n").find((l) => l.trim() !== "")?.trim() ?? "Feedback";
  const title = first.length > 80 ? `${first.slice(0, 79).trimEnd()}…` : first;
  const quoted = row.text
    .split("\n")
    .map((l) => `> ${l}`.trimEnd())
    .join("\n");
  const facts = factLines(row.facts);
  const sections = [
    "## What happened",
    "",
    quoted,
    "",
    "## What was expected",
    "",
    "",
    "## Steps",
    "",
    "1. ",
    "",
    "## Facts",
    "",
    ...(facts.length > 0 ? facts.map((f) => `- ${f}`) : ["- (none sent)"]),
    ...(row.kind === "session" && typeof row.seq === "number" ? [`- Reported at turn ${row.seq}`] : []),
  ];
  return { title, body: sections.join("\n"), labels: row.kind === "session" ? ["bug"] : [] };
}
