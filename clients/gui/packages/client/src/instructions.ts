// What a session's next prompt is read from (`context.get`), as layers a person reads
// (troupe #55): the agent's definition, the organisation's memory, a team's, a profile's
// chain, the person's own instruction file, the repository's files and its
// `.troupe/memory.md`, in the order the prompt reads them, nearer later, and the skills its
// agents read. The terminal UI's `/context` says the same in a line.
//
// The organisation's memory documents come from the plane: their source is the plane's URL
// and when this machine fetched them, or when the session started on the platform, and they carry
// the version in force. A file's source is its path; its "version" is the start of its hash.
// After them comes the person's own memory from the plane (`person`), the one layer they
// edit from here and an agent of theirs adds to with `remember`.

import type { MemoryBlameLine, MemoryLine } from "./admin.js";
import type { MemoryEntry } from "./entries.js";

/** One file or document `context.get` lists. */
export interface InstructionFile {
  scope: string;
  path: string;
  size: number;
  chars: number;
  budget: number;
  share?: number;
  status: string;
  reason?: string | null;
  trimmed?: number;
  hash?: string | null;
  applies?: string | null;
  imported_by?: string | null;
  /** A memory document's version in force, its owner's name and how it is called. */
  version?: number;
  name?: string | null;
  label?: string;
}

/** `context.get`'s answer. */
export interface InstructionsContext {
  budget: number;
  used: number;
  searched?: string[];
  files: InstructionFile[];
  /** Where the memory documents came from: the plane's URL and when it was fetched, or the activation. */
  memory_from?: { source: string | null; fetched_at: string | null } | null;
  /** Which layer each skill the session holds came from, where an agent is running to say. */
  skills?: Array<{ name: string; from: string }>;
}

/** Which layer a line is: who wrote it, from farthest to nearest. */
export type InstructionLayer = "organisation" | "team" | "profile" | "person" | "yours" | "repository" | "brief";

/** The person's own memory on the plane as they edit it (`me.memory`'s `user`, troupe #55). */
export interface OwnMemory {
  /** The version in force, 0 for none: what a save names it was edited from. */
  version: number;
  text: string;
  bytes: number;
  limit: number;
  changed_by?: string | null;
  changed_at?: string | null;
  plane_url?: string;
  /** Asked with `blame`: each line with who wrote it, the version it came in, and an agent's entry's session. */
  lines?: MemoryBlameLine[];
  /** Its `## Topic` sections as the plane reads them, each with who last changed it and when. */
  entries?: MemoryEntry[];
  /** The levels the person's sessions read before it, the organisation's and their teams', each with its text and its entries. */
  documents?: Array<{ scope: string; name: string | null; version: number; hash?: string; updated_at?: string | null; text: string; entries?: MemoryEntry[] }>;
  /** The organisation's name, for "Everyone at <name>". */
  organisation?: { name: string } | null;
  /**
   * Which levels above their own the person may change, as the plane says: the organisation's
   * for a platform admin, a team's for its admins. Absent from a plane from before it, which
   * lets nobody change them here. The plane still decides at every save.
   */
  roles?: { platform_admin: boolean; team_admin: string[] };
  /**
   * What agents of the person's proposed for a team's or the organisation's memory (troupe
   * #55): every one awaiting review, and those decided this week. Absent from a plane from
   * before proposals.
   */
  proposals?: MemoryProposal[];
}

/**
 * An entry an agent proposed for a team's memory or the organisation's (troupe #55), as the
 * plane keeps it: in no document until an administrator accepts it. `message` is the line
 * its session is told; `reason` a decline's sentence; `version` the version an accepted one
 * came in.
 */
export interface MemoryProposal {
  id: string;
  scope: "team" | "organisation";
  team: string | null;
  topic: string;
  entry: string;
  session_id: string | null;
  agent: string | null;
  where: "pod" | "machine";
  /** Whose session it came from. */
  by: string;
  state: "pending" | "accepted" | "declined";
  at: string;
  decided_by: string | null;
  decided_at: string | null;
  reason: string | null;
  version: number | null;
  message: string;
}

/** The person's own memory's history (`me.memory.history`): every version, one beside another. */
export interface OwnMemoryHistory {
  versions: Array<{ version: number; hash: string; bytes: number; changed_by: string | null; changed_at: string }>;
  /** The version shown, null for a document never saved. */
  version: number | null;
  text: string;
  against: number | null;
  against_text: string | null;
  diff: MemoryLine[];
}

/** Where this computer's copy of the plane's memory stands (`me.memory.status`). */
export interface MemoryStatus {
  plane_url: string | null;
  fetched_at: string | null;
  documents: Array<{ scope: string; name: string | null; version: number; hash: string }>;
  problem: string | null;
  in_force: Array<{ scope: string; name: string | null; version: number; hash: string }> | null;
  /** Whether the copy had the versions in force; null where the plane was not asked, and `reason` says why. */
  current: boolean | null;
  reason: string | null;
  sessions: Array<{ session_id: string; turn_at: string; documents: Array<{ scope: string; name: string | null; version: number; hash: string }>; current: boolean }>;
}

/** What a save of it answers: whether it changed anything, and the document as it now stands. */
export interface OwnMemorySaved {
  changed: boolean;
  entry?: string | null;
  /** The topic an appended entry went under. */
  topic?: string | null;
  user: OwnMemory;
}

/** What saving a text as it would do, written nowhere (`me.memory.preview` on the plane). */
export interface OwnMemoryPreview {
  version: number;
  bytes: number;
  limit: number;
  unchanged: boolean;
  diff: Array<{ op: "same" | "del" | "add"; text: string }>;
  effect: string;
}

/** One line of a session's instructions view. */
export interface InstructionRow {
  layer: InstructionLayer | "agent" | "skills";
  /** The layer, as a person reads it. */
  heading: string;
  /** The document or file: a memory document's label, a file's path short of the workspace. */
  what: string;
  /** A file's whole path, where `what` is short of it; else null. */
  path: string | null;
  /** Where it came from. */
  source: string;
  /** `version 5` for a memory document, the start of a file's hash, or empty. */
  version: string;
  /** When the session picks up a change to it. */
  read: string;
  /** Whether it reaches the prompt, and if not, why. */
  inForce: boolean;
  note: string;
}

const MEMORY = new Set(["organisation", "team", "profile", "person"]);

function layerOf(scope: string): InstructionLayer {
  if (scope === "organisation" || scope === "team" || scope === "profile" || scope === "person") return scope;
  if (scope === "user") return "yours";
  if (scope === "brief") return "brief";
  return "repository";
}

const HEADINGS: Record<InstructionLayer, string> = {
  organisation: "Organisation",
  team: "Team",
  profile: "Profile",
  person: "Yours",
  yours: "Yours",
  repository: "Repository",
  brief: "Project",
};

/**
 * When a change reaches the session. The memory documents and the files are read as each
 * turn begins: a save on the plane, or an edit on disk, is in the next turn's prompt. The
 * agent's definition is read as the session starts; a skill each time an agent asks for it.
 */
export const NEXT_TURN = "next turn";
export const AT_START = "at session start";
export const WHEN_ASKED = "when an agent asks for it";

function memorySource(from: InstructionsContext["memory_from"]): string {
  if (!from || !from.source) return "the plane";
  // The plane and the pod write it in the reader's words already: shown as it comes.
  if (from.fetched_at) return `${from.source}, fetched ${from.fetched_at}`;
  return from.source;
}

function fileSource(f: InstructionFile): string {
  if (f.imported_by) return `imported by ${f.imported_by}`;
  switch (f.scope) {
    case "user":
      return "your config directory, on this machine";
    case "root":
      return "the repository's root";
    case "nested":
      return "nearer, where the session works";
    case "brief":
      return "the repository's .troupe/";
    default:
      return f.scope;
  }
}

function shortHash(hash: string | null | undefined): string {
  if (!hash) return "";
  const hex = hash.replace(/^sha256:/, "");
  return hex.slice(0, 8);
}

function noteOf(f: InstructionFile): string {
  if (f.reason) return f.reason;
  if (f.status === "trimmed") return f.scope === "brief" ? `trimmed: ${f.trimmed ?? 0} characters cut` : `${f.trimmed ?? 0} characters cut`;
  if (f.status === "dropped") return "left out: the budget was spent on nearer files";
  if (f.status === "absent") return "absent";
  if (f.status === "disabled") return "off";
  if (f.scope === "brief" && f.status === "whole") return "whole";
  return f.applies ?? "";
}

/** The directory a path is in, either separator. */
const dirOf = (path: string): string => path.replace(/[\\/][^\\/]*$/, "");

/** `path` from `base` on, where it lies under it; else null. */
function under(base: string | null, path: string): string | null {
  if (!base) return null;
  const rest = path.slice(base.length);
  return path.startsWith(base) && /^[\\/]/.test(rest) ? rest.slice(1) : null;
}

/**
 * Where the repository's files are written from: the root's own file's directory, else
 * the directory that holds the project's `.troupe/memory.md`; and the person's own
 * directory, their file's.
 */
function bases(files: InstructionFile[]): { repository: string | null; yours: string | null } {
  const root = files.find((f) => f.scope === "root" && !f.imported_by);
  const brief = files.find((f) => f.scope === "brief");
  const own = files.find((f) => f.scope === "user" && !f.imported_by);
  return {
    repository: root ? dirOf(root.path) : brief ? dirOf(dirOf(brief.path)) : null,
    yours: own ? dirOf(own.path) : null,
  };
}

/** The skills an agent of the session read, each with how many times; none yet, said. */
const SKILL_SOURCES: Record<string, string> = {
  organisation: "the organisation",
  profile: "the profile's toolkit",
  troupe: "Troupe's own",
  repository: "the repository",
  yours: "yours",
};

export function skillsWords(skills: ReadonlyArray<{ name: string; calls: number }>, sources: ReadonlyArray<{ name: string; from: string }> = []): string {
  if (skills.length === 0) return "none yet";
  return skills
    .map((s) => {
      const from = sources.find((source) => source.name === s.name)?.from;
      const layer = from ? SKILL_SOURCES[from] : undefined;
      return `${s.name}, read ${s.calls === 1 ? "once" : `${s.calls} times`}${layer ? ` (${layer})` : ""}`;
    })
    .join("; ");
}

/**
 * Every layer of the session's prompt, in the order it reads them: the agent's own
 * definition first, then the organisation's, a team's and a worker profile's memory
 * documents, the person's own, their own file, the repository's files and the project's
 * `.troupe/memory.md`, and last the skills its agents read, which reach the conversation
 * as they ask for them. A file found and not read stays listed, saying why, so nobody looks
 * for one that never reached the prompt. A file is written short of the repository (or of
 * the person's own directory), its whole path kept beside. The agent is named where the
 * session says which; neither `context.get` nor `instructions_loaded` carries its
 * definition's version, so its row has none.
 */
export function instructionLayers(context: InstructionsContext, session: { agent?: string | null; skills?: ReadonlyArray<{ name: string; calls: number }> } = {}): InstructionRow[] {
  const base = bases(context.files);
  const files = context.files.map((f): InstructionRow => {
    const layer = layerOf(f.scope);
    const memory = MEMORY.has(f.scope);
    const short = memory ? null : under(f.scope === "user" ? base.yours : base.repository, f.path);
    return {
      layer,
      heading: HEADINGS[layer],
      what: memory ? (f.label ?? f.path) : (short ?? f.path),
      path: short === null ? null : f.path,
      source: memory ? memorySource(context.memory_from) : fileSource(f),
      version: memory ? `version ${f.version ?? "?"}` : shortHash(f.hash),
      read: NEXT_TURN,
      inForce: ["whole", "trimmed"].includes(f.status) || (memory && f.status !== "skipped"),
      note: noteOf(f),
    };
  });
  const agent: InstructionRow = {
    layer: "agent",
    heading: "Agent",
    what: session.agent ?? "the session's agent",
    path: null,
    source: "",
    version: "",
    read: AT_START,
    inForce: true,
    note: "its definition",
  };
  const skills: InstructionRow = {
    layer: "skills",
    heading: "Skills read",
    what: skillsWords(session.skills ?? [], context.skills),
    path: null,
    source: "",
    version: "",
    read: WHEN_ASKED,
    inForce: true,
    note: "",
  };
  return [agent, ...files, skills];
}
