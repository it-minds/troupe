// The fold. A transcript is a projection over the session's events in the order the
// server delivered them, and nothing else: no client state is authoritative, and
// replaying the same events from seq 0 on a second client produces the same list.
//
// Durable events build the record. Ephemerals only paint what is happening right now —
// the message being produced, the agent's state, who else is here — and may be dropped
// under load without changing what the transcript says.

import { upgradedText } from "./bundle.js";
import type { AskedQuestion } from "./questions.js";
import { repositoryChangedText } from "./repositories.js";
import { named } from "./people.js";
import { type ProposalDecision, type ProposalResult, type ProposalState, proposalOf } from "./proposals.js";
import { when } from "./remote.js";
import { foldScratch, scratchDocumentOf } from "./scratch.js";
import { sensitiveLine, sensitiveOf } from "./sensitive.js";
import { countCall, noCalls } from "./toolCounts.js";
import { type ToolView, toolViewOf } from "./views.js";
import type { ToolCounts } from "./toolCounts.js";
import type { SensitiveMark } from "./sensitive.js";
import type { DurableEvent, LlmDeltaData, LoopInfo, ScratchDocument, TroupeEvent } from "./types.js";
import { isDurable } from "./types.js";
import { durationWords, moneyWords } from "./words.js";

/** A `data` field the server replaced with a reference because it ran past 16 KiB. */
export interface BlobRef {
  blob: string;
  size: number;
  preview?: string;
  truncated?: boolean;
}

export function isBlobRef(v: unknown): v is BlobRef {
  return typeof v === "object" && v !== null && typeof (v as BlobRef).blob === "string";
}

export interface TodoItem {
  id: string;
  content: string;
  status: string;
}

/** One thing a person may answer a question with. */
export interface QuestionOption {
  label: string;
  description: string | null;
}

export type Entry =
  /** Something a person (or watch mode) said. `author` is the subject where there is one. */
  | {
      kind: "user";
      seq: number;
      agent: string[];
      text: string;
      author: string | undefined;
      /** The author's name, where the event's actor carries one (troupe #931); absent from an older server's. */
      authorName?: string;
      source: string;
      /** `plane` for a person who sent it from another device, through the plane (troupe #58). */
      via?: string;
    }
  /** What the model answered. Empty answers (a pure tool call) produce no entry. */
  | { kind: "assistant"; seq: number; agent: string[]; text: string; model: string | undefined; costMicros: number | undefined }
  | {
      kind: "tool";
      seq: number;
      agent: string[];
      callId: string;
      name: string;
      args: unknown;
      /** Undefined while the call is still running. */
      ok: boolean | undefined;
      content: string | BlobRef | undefined;
      /** When its events were written, in milliseconds, for the duration its frame's header says (troupe #474). */
      startedAt: number | undefined;
      endedAt: number | undefined;
      /**
       * A `finish`'s: what Troupe counted its agent's file tools changing, off the report its
       * `agent_done` carries, in this library's words (troupe #968). Absent until then, and
       * from a report from before the parts.
       */
      changed?: string;
      /**
       * Why a call that did not run was refused, where a client shows it apart from a
       * failure: `sensitive`, a sensitive session's rule (troupe #1239), its `content` the
       * harness's sentence. Absent from every other result.
       */
      refused?: string;
      /**
       * The call's view (troupe #1350): a page its server made for this result, which a
       * client frames with `view.open`. Absent from a call with none.
       */
      view?: ToolView;
      /** Why a view the call had was not kept, in the harness's words. */
      viewError?: string;
      /**
       * An MCP call that wrote its answer to a workspace file (`save_answer_to`): where and
       * how big, `content` the path, size and first lines. Absent from every other result.
       */
      saved?: SavedAnswer;
    }
  /**
   * What the model thought before it answered, kept where the reply it came before lands
   * (troupe #474): as this client saw it stream, or, in a transcript replayed from the log,
   * as the reply's reasoning blocks carry it (troupe #659). `ms` is how long it streamed,
   * from its first delta to the reply, by this client's clock; a replay has no time to say.
   */
  | { kind: "reasoning"; seq: number; agent: string[]; text: string; ms: number | undefined }
  /**
   * A document an agent put in the session's scratchpad with `show` (issue #472), in place
   * of the call: what it is called and how big, and which write of its name this was once
   * the call's `scratch_updated` said. Never its text, which the call's arguments carry
   * and the scratchpad reads with `fs.read`.
   */
  | {
      kind: "scratch";
      seq: number;
      agent: string[];
      callId: string;
      /** The document's name, `plan.md`; empty while a call whose arguments ran past 16 KiB waits for its event. */
      name: string;
      title: string;
      /** The document's own `kind`: `markdown`, `mermaid`, `json`, `csv` or `text`, once known. */
      format: string | undefined;
      /** Bytes. */
      size: number | undefined;
      /** From `scratch_updated`: 1 for the first write of the name, 2 for the second, … */
      version: number | undefined;
      /** Undefined while the call is still running. */
      ok: boolean | undefined;
      /** What a call that failed answered. */
      error: string | undefined;
    }
  | {
      kind: "approval";
      seq: number;
      agent: string[];
      callId: string;
      tool: string;
      args: unknown;
      /** `allow`, `deny`, `allow_session`, once somebody answered. */
      decision: string | undefined;
      /** Set when another client got there first. */
      resolvedBy: string | undefined;
      /** Who answered it, the subject `approval_decided`'s actor names; absent where it names nobody. */
      decidedBy?: string;
      /** Their name, where the actor carries one (troupe #931). */
      decidedByName?: string;
      /** Set when it ended unanswered: its call was cancelled, or timed out while it waited. */
      closed: boolean;
      /**
       * A delegation a person asked to see first (troupe Decision 850): what the gate
       * shows. Absent from every other approval.
       */
      delegation?: DelegationGate;
      /**
       * An agent's publication, for the person to say whom it is for before it is
       * published (`publish_artifact`): what the gate shows. Absent from every other approval.
       */
      publication?: PublicationGate;
      /**
       * What its answer carried: for a delegation the agent it went to, for a publication
       * whom it is for and whose it is; the parts edited, and the word back.
       */
      answered?: GateAnswered;
      /**
       * The per-tool rule of the configuration that asked (troupe #658): an "allow for the
       * session" does not stop the next such call asking. Absent where no rule asked.
       */
      rule?: { rule: string; scope: string; source: string | null };
      /**
       * The folder the call acts in, as the server said it (troupe #932): the call's own,
       * else the session's workspace. Absent from a server from before it.
       */
      cwd?: string;
      /**
       * A call that saves its answer to a file: the path, and which tools need the yes,
       * `write_file` among them where the write asks. Absent from every other approval.
       */
      save?: SaveGate;
    }
  /**
   * A subagent handed a brief: `task` is its first message, the parts under their names,
   * and `brief` the parts themselves, absent from a log written before briefs had them
   * (troupe Decision 847).
   */
  | {
      kind: "delegation";
      seq: number;
      agent: string[];
      callId: string;
      child: string;
      /** The child's agent path, where its brief arrives as its first message. */
      childPath: string[];
      task: string;
      brief: Array<[string, string]>;
      /**
       * Started in the background (`wait: false`, troupe Decision 853): its call answered at
       * once, and its end reaches its parent later, once, as a `user_input` from `subagent`.
       */
      background: boolean;
    }
  /**
   * That brief as the subagent was handed it, its first message: from the agent that
   * delegated, not from a person, and laid out as its parts under their names (troupe
   * Decision 852). `parts` is empty for a log written before briefs had them.
   */
  | {
      kind: "brief";
      seq: number;
      agent: string[];
      /** The agent that delegated it. */
      from: string[];
      child: string;
      parts: Array<[string, string]>;
      text: string;
    }
  /**
   * A question for a person: the agent's `ask_user`, or the harness asking whether to
   * spend more once a budget is gone (`asked: "budget"`, troupe-remote Decision 660).
   * Options to pick from, free text always allowed, first answer wins.
   */
  | {
      kind: "question";
      seq: number;
      agent: string[];
      callId: string;
      question: string;
      options: QuestionOption[];
      multiple: boolean;
      asked: "agent" | "budget";
      /**
       * Several questions asked at once, answered together by id; absent for one, and
       * where a server sends none, when `question` says them all.
       */
      questions?: AskedQuestion[];
      /** What each of them was answered with, by id; absent where one text answered all. */
      answers?: Record<string, string>;
      /**
       * Text the question is about, shown as it is beneath it: the prompt a workspace's
       * command would send, when it asks before it is first sent (troupe Decision 814).
       */
      preview?: string;
      /**
       * The answer's text once given: for the budget question `allow`, `always` or `deny`,
       * and for the failure guard's `stop` or `continue`, which the harness says itself
       * when nobody is there to ask.
       */
      answer: string | undefined;
      /** Who answered it, the subject `question_answered`'s actor names; absent where it names nobody. */
      answeredBy?: string;
      /** Their name as the actor carries it; absent where it is only the subject again. */
      answeredByName?: string;
      /** Set when it ended unanswered: a cancel reached it, or its call timed out while it waited. */
      closed: boolean;
    }
  | { kind: "todo"; seq: number; agent: string[]; items: TodoItem[]; source: string }
  /**
   * What a turn cost, under it once it ended (troupe-remote Decision 769): `text` is the
   * line, in the terminal client's words (`turnLine`). A subagent's is its task's.
   */
  | { kind: "turn"; seq: number; agent: string[]; turn: TurnCost; text: string }
  /**
   * A file the agent made for the person (`file_ready`, `write_file` with `deliverable`):
   * `path` in the session's workspace, as `fs.read` reads it, with the `hash` that read
   * answers; `localPath` where it already is when the session runs on this machine.
   */
  | { kind: "file"; seq: number; agent: string[]; path: string; size: number; hash: string; title: string | undefined; localPath: string | undefined }
  /**
   * Lifecycle: started, switched, compacted, done, cancelled, dormant, resumed, errors.
   * `mark` on the line that says it became sensitive, for a view that says whose rules hold
   * it where the session runs (`sensitiveLine` with `here`); `text` says the profile's.
   * `lookup` on a failed model call's line, what its gateway's operator can find it by.
   */
  | {
      kind: "system";
      seq: number;
      agent: string[];
      type: string;
      text: string;
      mark?: SensitiveMark;
      compaction?: Compaction;
      lookup?: CallLookup;
    }
  /**
   * Something the harness offers the session's owner (troupe #1208): a card while it is
   * open, which only the owner answers, and its answer's line once it is not. Nothing waits
   * for it.
   */
  | ({ kind: "proposal"; seq: number; agent: string[] } & ProposalState)
  /**
   * Where a transcript opened from a checkpoint begins (troupe #1182): what the compaction
   * said of everything before it, and when that compaction was written. `seq` is the checkpoint's
   * `through`; what came before is drawn above it as it is paged in.
   */
  | { kind: "earlier"; seq: number; agent: string[]; summary: string; at: string | undefined };

/**
 * What a `compacted` replaced the conversation before it with (troupe #1272): the summary
 * the agent now remembers that part by, the log's seq it stands for everything through
 * (`folded_through`), and the model that wrote it. Absent from a log written before each.
 */
export interface Compaction {
  summary: string;
  through: number | undefined;
  model: string | undefined;
}

/**
 * What a failed model call can be looked up by at the gateway in front of the provider
 * (troupe #1540): the gateway's own request id where the answer's headers gave one
 * (`by: "gateway"`), else the id the call was sent with (`by: "us"`), which a gateway that
 * logs its requests' headers has as `x-request-id`. Absent from an `llm_error` that is not
 * one call's, and from one written before either.
 */
export interface CallLookup {
  id: string;
  by: "gateway" | "us";
}

function callLookupOf(data: Record<string, unknown>): CallLookup | undefined {
  const gateway = data["gateway"];
  const theirs = gateway && typeof gateway === "object" ? str((gateway as Record<string, unknown>)["request_id"]) : "";
  if (theirs) return { id: theirs, by: "gateway" };
  const ours = str(data["request_id"]);
  return ours ? { id: ours, by: "us" } : undefined;
}

/** The lookup as a line says it, labelled by whose id it is. */
export function callLookupText(lookup: CallLookup): string {
  return lookup.by === "gateway" ? `Gateway request id ${lookup.id}` : `Request id ${lookup.id}, sent with the call (the gateway gave none)`;
}

function compactionOf(data: Record<string, unknown>): Compaction {
  return {
    summary: str(data["summary"]),
    through: num(data["folded_through"]) ?? undefined,
    model: str(data["model"]) || undefined,
  };
}

/** Which part a compaction folded, and who wrote its summary, after the line's colon; nothing where the log does not say. */
function foldedWords(c: Compaction): string {
  if (c.model && c.through !== undefined) return `: ${c.model} summarised everything through event ${c.through}`;
  if (c.through !== undefined) return `: everything through event ${c.through} summarised`;
  if (c.model) return `: summarised by ${c.model}`;
  return "";
}

/**
 * The session's latest loop towards its goal (`session.loop.start`), as its events say:
 * running from `loop_started` until `loop_stopped`, which says why.
 */
export interface LoopState {
  id: string;
  state: "running" | "stopped";
  /** The iteration running, or the last one run; 0 until the first starts. */
  iteration: number;
  max: number | null;
  /** From `loop_stopped`: `goal_complete`, `max_iterations`, `requested`, … */
  reason: string | undefined;
  detail: string | undefined;
  /** The evidence `goal_complete` gave. */
  summary: string | undefined;
  iterations: number | undefined;
}

/**
 * Tokens one model call or several used, as `llm_response.usage` says them: disjoint, so
 * the first three add up to what was sent.
 */
export interface TokenUsage {
  input_tokens: number;
  cache_read: number;
  cache_write: number;
  output_tokens: number;
}

/** How full the model's context is: the tokens in it, and the window when the harness says it. */
export interface ContextFill {
  used: number;
  window: number | undefined;
}

/**
 * A `context_status` event's fill (troupe #920): `{window_tokens, used_tokens}`, both
 * whole numbers, the window more than none. Anything else is not one, and is ignored.
 */
export function contextStatus(data: Record<string, unknown>): ContextFill | null {
  const window = data["window_tokens"];
  const used = data["used_tokens"];
  if (typeof window !== "number" || typeof used !== "number") return null;
  if (!Number.isInteger(window) || !Number.isInteger(used) || window <= 0 || used < 0) return null;
  return { used, window };
}

/**
 * What a turn cost, from the `turn` on the event that ends it (`turn_ended`, `cancelled`,
 * `agent_done`): its model calls, its subagents' and a compaction's summariser's among
 * them, their tokens, and the money of those that were priced. `unpriced` counts the
 * calls nobody priced, which `cost_micros` leaves out rather than counting as free.
 */
export interface TurnCost extends TokenUsage {
  calls: number;
  cost_micros: number;
  unpriced: number;
}

/** An input this client sent that the server has not yet echoed back. */
export interface PendingInput {
  commandId: string;
  text: string;
  /** `true` once `input_queued` said the server has it but the turn is still running. */
  queued: boolean;
}

/** A subagent's calls and end as the events folded say them. */
export interface AgentFacts {
  calls: number;
  /** The `agent_done` reason, once it has ended; absent while it runs. */
  ended?: string;
}

export interface TranscriptState {
  entries: Entry[];
  /** Text of the answer currently streaming, root agent only. Cleared by `llm_response`. */
  streaming: string;
  /** Thinking blocks streaming alongside it. */
  thinking: string;
  /** When the thinking being streamed began, by this client's clock; undefined while none streams. */
  thinkingAt: number | undefined;
  /** Per-agent-path state from `agent_state` ephemerals; `""` is the root. */
  agentState: Record<string, string>;
  /**
   * What the events this view folded say of each subagent, by the same path key: the calls
   * of its that ended, and why it ended once it has. A checkpoint carries neither, so a
   * view opened from one counts from there (`earlier` is set).
   */
  agentFacts: Record<string, AgentFacts>;
  /** What the root agent has been through in its turn, for the curtain line (troupe #474). Live only. */
  curtain: CurtainState;
  /** Optimistic sends, in send order, keyed by command id. */
  pending: PendingInput[];
  todo: TodoItem[];
  presence: PresenceMember[];
  profile: string | undefined;
  bundleVersion: string | undefined;
  lastSeq: number;
  /**
   * When the session began: the `ts` its first event (seq 1) was written at, in
   * milliseconds, which the curtain's divider says; undefined until that event is folded,
   * or where it carries no time (a replay with none).
   */
  startedAt: number | undefined;
  /** The last `llm_error`, cleared by the next successful response. */
  error: string | undefined;
  /** Set once the root agent reports it has finished; its `agent_done.reason`. */
  doneReason: string | undefined;
  /**
   * The limit a root that ended `budget_exhausted` ran into, as its `agent_done` or the
   * `budget_exhausted` after it names it (`wall_clock`, `max_turns`, ...); undefined otherwise.
   */
  doneLimit: string | undefined;
  /**
   * Each budget dimension's ceiling (`turns`, `input`, `output`, `wall` in milliseconds),
   * as the root's last `budget_warning` or `budget_ask_started` said it: what names a
   * spent limit with its number.
   */
  limits: Record<string, number>;
  /**
   * How the root agent's last turn failed, when the harness ended it so: `agent_failed`,
   * a root that kept crashing, with what it raised; the session stops after it (Decision
   * 727). Cleared by the next turn's input.
   */
  failed: { reason: string; detail: string | undefined } | undefined;
  /**
   * Summed from every `llm_response.gateway.cost_micros` and a compaction's summariser's
   * (`compacted.gateway`); undefined if none said.
   */
  costMicros: number | undefined;
  /**
   * The model calls nobody priced, which `costMicros` leaves out: summed from the `turn`
   * on each event that ends a root turn (`turn_ended`, `cancelled`, `agent_done`), which
   * counts its subagents' too. Undefined until a turn said one; a checkpoint says none.
   */
  unpriced?: number | undefined;
  /** The session's tokens: every `llm_response.usage`, and a compaction's summariser's. */
  usage: TokenUsage | undefined;
  /**
   * How full the model's context is: `used`, the tokens the root agent's last model call
   * sent (its `usage`'s input, cache read and cache write), and `window`, the model's
   * context window, which only a `context_status` event says (troupe #920); undefined
   * before the first call.
   */
  context: ContextFill | undefined;
  /** The session's goal from `goal_set`, until `goal_cleared`: what every turn works towards. */
  goal: string | undefined;
  /** The session's own reasoning effort, from `session_effort_changed`; undefined for none. */
  effort: string | undefined;
  /** The session's own temperature, likewise. */
  temperature: number | undefined;
  /** Counts what may move the effort a call sends: a change, a switch, a note. A client asks again. */
  effortRound: number;
  /** The latest loop towards the goal, running or how it ended; undefined before the first. */
  loop: LoopState | undefined;
  /**
   * The latest `onboarding_suggested`, which a session's start writes when onboarding or
   * the brief is due (troupe Decisions 827 and 835). A client with the daemon to ask turns
   * it into questions over `onboard.plan`; its line says it where nothing asks.
   */
  onboarding: OnboardingSuggested | undefined;
  /**
   * The session's scratchpad (issue #472): every document an agent wrote with `show`, at its
   * latest version, in the order each name was first written, from `scratch_updated`.
   */
  scratch: ScratchDocument[];
  /**
   * Each tool the session's agents called and each skill they read, with how many times
   * (troupe #1380): a checkpoint's `tools` and `skills`, and every `tool_call_completed`
   * after it, counted as the harness counts them (`countCall`).
   */
  toolCounts: ToolCounts;
  /**
   * Whose a pod session is since its owner last changed it (troupe #1169), from
   * `session_visibility_changed`: `team` or `private`; undefined until the log says, when
   * the session's row is the word.
   */
  visibility?: string | undefined;
  /**
   * How long the session lasts (troupe #1209), from `session_created` and then
   * `session_lifespan_changed`: `throwaway`, `normal` or `persistent`; undefined until the
   * log says, when the session's row is the word.
   */
  lifespan?: string | undefined;
  /**
   * Since when, and by what, the session is sensitive (troupe #1239), from
   * `session_marked_sensitive` or a checkpoint's facts; undefined until the log says, when
   * the session's row is the word. Nothing clears it.
   */
  sensitive?: SensitiveMark | undefined;
  /**
   * A laptop's session steered through the plane, while its laptop is away and once it is
   * back (troupe #932): `offer_paused` says why it went (`stopped`, its daemon said it was
   * stopping; `offline`, it went without a word, asleep or out of reach) and since when,
   * and `offer_resumed` that it is back, which holds until the session next says anything.
   */
  laptop?: LaptopPresence;
  /** Opened from a checkpoint (troupe #1182): what is drawn of the session before it. */
  earlier?: EarlierState;
}

/**
 * The part of a session before the checkpoint a transcript opened from: the events paged in
 * so far with `session.events`, oldest first, and whether there are more before them. Its
 * entries are drawn above the `earlier` entry; the head's facts are the checkpoint's and the
 * tail's, never these.
 */
export interface EarlierState {
  /** The checkpoint's `through`: every event at or below it is history. */
  through: number;
  /** The first seq paged in, `through + 1` before the first page. */
  from: number;
  /** Whether there is history before `from` still to page in. */
  more: boolean;
  events: DurableEvent[];
  /** How many entries at the front of `entries` the history is, ahead of the `earlier` entry. */
  drawn: number;
  /**
   * The tail's events that answer an entry of the history (a call a background child
   * started before the checkpoint and ended after it), folded onto each page as it comes.
   */
  late: DurableEvent[];
  /** The approvals and questions the checkpoint said were open: drawn once, in the tail. */
  seeded: string[];
}

/** Where a relayed session's laptop is, as the plane said it on the session's stream. */
export type LaptopPresence = { state: "away"; reason: string; since: string | undefined } | { state: "back" };

/** A phase of the root agent's turn the curtain line counts: what its `agent_state` says it does. */
export type CurtainPhase = "thinking" | "acting" | "compacting";

/**
 * The root agent's turn as the curtain line reads it (docs/design/frames.md §7): how many
 * times it has thought, acted and compacted since the turn began, which picks the line's
 * words so none repeats within a turn, and when what it does now began, by this client's
 * clock, for the time the line says.
 */
export interface CurtainState {
  phases: Partial<Record<CurtainPhase, number>>;
  since: number | undefined;
  /**
   * What the root agent is waited on, by this client's clock: when its turn's prompt
   * was taken (`sentAt`), when the daemon's model request went out (`requestAt`) and
   * when the first byte came back (`byteAt`, a delta, a reply or a model error). A
   * request older than the prompt is the last turn's, and a byte older than the request
   * answered the last one; the phases are read by comparing the three.
   */
  sentAt: number | undefined;
  requestAt: number | undefined;
  byteAt: number | undefined;
  /** Which turn of the session this is, counted from one: the picking rule's seed, with the session's id. */
  turn: number;
  /** When the turn began, by this client's clock: past a few minutes the line says it is a long one. */
  turnAt: number | undefined;
}

/**
 * How a fold is told the time, for what only this client sees as it happens: when the
 * reasoning being streamed began and the root agent's state last changed. Durable events
 * carry their own and need none of it.
 */
export interface FoldOptions {
  now?: number;
}

/** What `onboarding_suggested` says is due, and where. */
export interface OnboardingSuggested {
  seq: number;
  /** The workspace as the daemon resolved it, which `onboard.plan` is asked about. */
  workspace: string | undefined;
  /** `first`, `outdated` or `none`; absent from a daemon before the questions (Decision 827's notice only). */
  due: string | undefined;
  /** `first`, `stale`, `outdated` or `none`, the same way. */
  briefDue: string | undefined;
  /**
   * What the harness's sentence was made of, for a client that words it for its own
   * surface: the parts due (`first`, `outdated`, `brief`), the workspace's proposals by
   * kind (`instructions`, `rules`, ...), how many files a client would ask about, and the
   * versions the outdated parts name. Empty or undefined from a daemon that sent none.
   */
  reasons: string[];
  proposals: Record<string, number>;
  files: number | undefined;
  onboardedVersion: number | undefined;
  onboardingVersion: number | undefined;
  briefVersion: number | undefined;
  surveyVersion: number | undefined;
}

/** The kinds of file an `onboarding_suggested` counts, in the harness's order, and their words. */
const ONBOARD_KINDS: Array<[string, string, string]> = [
  ["instructions", "AGENTS.md", "AGENTS.md files"],
  ["rules", "rule", "rules"],
  ["agents", "agent", "agents"],
  ["commands", "command", "commands"],
  ["skills", "skill file", "skill files"],
  ["workflows", "workflow", "workflows"],
  ["mcp", "MCP servers file", "MCP servers files"],
  ["other", "other file", "other files"],
];

/**
 * The files an `onboarding_suggested` would bring in, in words: "1 AGENTS.md and 2 rules"
 * by kind as the harness counts them, else "4 files"; undefined when it said neither.
 */
export function onboardingFiles(o: Pick<OnboardingSuggested, "proposals" | "files">): string | undefined {
  const words: string[] = [];
  for (const [kind, one, many] of ONBOARD_KINDS) {
    const n = o.proposals[kind];
    if (n !== undefined && n > 0) words.push(n === 1 ? `1 ${one}` : `${n} ${many}`);
  }
  if (words.length > 0) return words.length === 1 ? words[0] : `${words.slice(0, -1).join(", ")} and ${words.at(-1)}`;
  if (o.files !== undefined && o.files > 0) return o.files === 1 ? "1 file" : `${o.files} files`;
  return undefined;
}

export interface PresenceMember {
  subject: string;
  display_name?: string;
  /** What they are doing: `joined`, `viewing`, `typing`, `away`; `left` once they went. */
  state?: string;
  /** `plane` for somebody attached through the plane's relay, steering from another device. */
  via?: string;
  /** How many of their connections under this `via` this view has heard of; one entry for them all. */
  attached?: number;
  [k: string]: unknown;
}

/** The people a session's presence says are there now: everybody heard of but those who left. */
export function presentMembers(state: Pick<TranscriptState, "presence">): PresenceMember[] {
  return state.presence.filter((p) => p.subject && p.state !== "left");
}

/**
 * Whether two or more people steer the session, as far as this transcript knows: everyone
 * its presence has heard of, whoever wrote a message, answered an approval or a question,
 * and the reader. One alone is the session most people have, where an answer needs no author.
 */
export function severalSteer(state: Pick<TranscriptState, "presence" | "entries">, self: string | undefined): boolean {
  const people = new Set<string>();
  if (self) people.add(self);
  for (const p of state.presence) if (p.subject) people.add(p.subject);
  for (const en of state.entries) {
    if (en.kind === "user" && en.author) people.add(en.author);
    if (en.kind === "approval" && en.decidedBy) people.add(en.decidedBy);
    if (en.kind === "question" && en.answeredBy) people.add(en.answeredBy);
  }
  return people.size >= 2;
}

export const emptyTranscript: TranscriptState = {
  entries: [],
  streaming: "",
  thinking: "",
  thinkingAt: undefined,
  agentState: {},
  agentFacts: {},
  curtain: { phases: {}, since: undefined, sentAt: undefined, requestAt: undefined, byteAt: undefined, turn: 0, turnAt: undefined },
  pending: [],
  todo: [],
  presence: [],
  profile: undefined,
  bundleVersion: undefined,
  lastSeq: 0,
  startedAt: undefined,
  error: undefined,
  doneReason: undefined,
  doneLimit: undefined,
  limits: {},
  failed: undefined,
  costMicros: undefined,
  usage: undefined,
  context: undefined,
  goal: undefined,
  effort: undefined,
  temperature: undefined,
  effortRound: 0,
  loop: undefined,
  onboarding: undefined,
  scratch: [],
  toolCounts: noCalls,
};

/** The root agent is the one-element path; everything deeper is a subagent. */
export const isRoot = (agent: string[]): boolean => agent.length <= 1;
const pathKey = (agent: string[]): string => agent.slice(1).join("/");
const withFacts = (facts: Record<string, AgentFacts>, agent: string[], change: (was: AgentFacts) => AgentFacts): Record<string, AgentFacts> =>
  isRoot(agent) ? facts : { ...facts, [pathKey(agent)]: change(facts[pathKey(agent)] ?? { calls: 0 }) };
const samePath = (a: string[], b: string[]): boolean => a.length === b.length && a.every((p, i) => p === b[i]);

/** The brief a delegation handed its child, as the child's first message at `seq`. */
function briefOf(delegation: Extract<Entry, { kind: "delegation" }>, seq: number): Extract<Entry, { kind: "brief" }> {
  return {
    kind: "brief",
    seq,
    agent: delegation.childPath,
    from: delegation.agent,
    child: delegation.child,
    parts: delegation.brief,
    text: delegation.task,
  };
}
/** Whether `agent` is the agent at `path` or one under it. */
const within = (agent: string[], path: string[]): boolean => agent.length >= path.length && path.every((part, i) => agent[i] === part);

function textOf(message: unknown): string {
  const content = (message as { content?: Array<{ type?: string; text?: string }> } | undefined)?.content ?? [];
  let out = "";
  // The model's thinking is not its answer, in either spelling (troupe-remote Decision 658).
  for (const block of content) if (typeof block.text === "string" && block.type !== "thinking" && block.type !== "reasoning") out += block.text;
  return out;
}

/**
 * The reasoning a logged reply carries: its reasoning blocks' text, in either spelling, in
 * order. A redacted block has no words to show.
 */
function reasoningOf(message: unknown): string {
  const content = (message as { content?: Array<{ type?: string; text?: string; thinking?: string; redacted?: boolean }> } | undefined)?.content ?? [];
  const parts: string[] = [];
  for (const block of content) {
    if ((block.type !== "reasoning" && block.type !== "thinking") || block.redacted === true) continue;
    const text = typeof block.text === "string" ? block.text : typeof block.thinking === "string" ? block.thinking : "";
    if (text.trim() !== "") parts.push(text);
  }
  return parts.join("\n\n");
}

/**
 * A brief's five parts and a finish's, in the order they are read (troupe Decision 847): a
 * `delegate` call's args and `delegation_started.brief` carry the first, a `finish` call's
 * args the second.
 */
export const BRIEF_PARTS = ["goal", "context", "constraints", "deliverable", "do_not"] as const;
export const FINISH_PARTS = ["summary", "changed", "ran", "passed", "unverified", "needs"] as const;

/**
 * What the gate shows of a delegation a person asked to see first (troupe Decision 850):
 * the agent, where its definition is (`agents.get` by that name opens it; the gate never
 * edits one), the brief's parts, the tools the child will hold with each one's permission,
 * its share of the budget, its depth and the deepest it may go, and the subagents it could
 * go to instead.
 */
export interface DelegationGate {
  agent: string;
  definition: { name: string; layer: string | null; path: string | null; description: string | null };
  brief: Record<string, string>;
  tools: { name: string; permission: string }[];
  budgetShare: number | null;
  depth: number | null;
  maxDepth: number | null;
  agents: { name: string; description: string }[];
}

/**
 * What the gate shows of an agent's publication before it is published: the title, kind
 * and file count the agent sent; for a new artifact the organisation switch it proposed
 * (`visibility`, null where it said nothing), the teams that would read it (`teams`, those
 * it named or, where it named none, those the plane ticks by default: the teams granted the
 * session's profile), and whose it proposed it be (`owner`, null for the publisher's); for a
 * new version the artifact (`id`) and who reads it now in the plane's words (`access`),
 * which the version keeps; and its note.
 */
export interface PublicationGate {
  title: string;
  kind: string;
  files: number;
  visibility: string | null;
  teams: string[] | null;
  owner: "me" | "team" | null;
  id: string | null;
  access: string | null;
  note: string | null;
}

/**
 * What an answer may carry besides its word, as `approval.respond` sends it, each a key
 * beside `decision`: for a delegation the agent it goes to and the parts of the brief
 * edited; for a new artifact's publication who reads it (`visibility`, `private` or
 * `organisation`, and `teams`, the whole set) and whose it is (`owner`); a new version keeps
 * both, and the harness drops either sent for one; a word back with a denial.
 */
export interface GateAnswer {
  agent?: string;
  brief?: Partial<Record<(typeof BRIEF_PARTS)[number], string>>;
  visibility?: string;
  teams?: string[];
  owner?: "me" | "team";
  reason?: string;
  /** With `allow_always`: where the person's rule is kept, the workspace's own file or their `config.yaml` (troupe #920). */
  scope?: "workspace" | "everywhere";
}

/** A saved MCP answer, as `tool_call_completed` says it. */
export interface SavedAnswer {
  path: string;
  bytes: number;
  /** For text. */
  lines?: number;
  /** Saved from a tool marked as returning outside text. */
  outside?: boolean;
}

/** What an approval of a call that saves its answer asks about. */
export interface SaveGate {
  path: string;
  asks: string[];
}

function savedOf(raw: unknown): SavedAnswer | undefined {
  if (typeof raw !== "object" || raw === null) return undefined;
  const s = raw as Record<string, unknown>;
  const size = s["bytes"];
  if (typeof s["path"] !== "string" || s["path"] === "" || typeof size !== "number") return undefined;
  return { path: s["path"], bytes: size, ...(typeof s["lines"] === "number" ? { lines: s["lines"] } : {}), ...(s["outside"] === true ? { outside: true } : {}) };
}

function saveOf(raw: unknown): SaveGate | undefined {
  if (typeof raw !== "object" || raw === null) return undefined;
  const s = raw as Record<string, unknown>;
  const asks = s["asks"];
  if (typeof s["path"] !== "string" || s["path"] === "" || !Array.isArray(asks) || !asks.every((a) => typeof a === "string")) return undefined;
  return { path: s["path"], asks: asks as string[] };
}

/** What `approval_decided` says the answer carried. */
export interface GateAnswered {
  agent?: string;
  visibility?: string;
  teams?: string[];
  owner?: "me" | "team";
  edited?: string[];
  reason?: string;
}

function publicationOf(raw: unknown): PublicationGate | undefined {
  if (typeof raw !== "object" || raw === null) return undefined;
  const p = raw as Record<string, unknown>;
  const text = (v: unknown): string | null => (typeof v === "string" && v !== "" ? v : null);
  const owner = p["owner"] === "me" || p["owner"] === "team" ? p["owner"] : null;
  const teams = Array.isArray(p["teams"]) ? p["teams"].filter((t): t is string => typeof t === "string" && t !== "") : null;
  return {
    title: str(p["title"]),
    kind: str(p["kind"], "file"),
    files: num(p["files"]) ?? 0,
    visibility: text(p["visibility"]),
    teams,
    owner,
    id: text(p["id"]),
    access: text(p["access"]),
    note: text(p["note"]),
  };
}

function gateOf(raw: unknown): DelegationGate | undefined {
  if (typeof raw !== "object" || raw === null) return undefined;
  const g = raw as Record<string, unknown>;
  const def = (typeof g["definition"] === "object" && g["definition"] !== null ? g["definition"] : {}) as Record<string, unknown>;
  const text = (v: unknown): string | null => (typeof v === "string" && v !== "" ? v : null);
  const list = (v: unknown): Record<string, unknown>[] => (Array.isArray(v) ? v.filter((x): x is Record<string, unknown> => typeof x === "object" && x !== null) : []);
  return {
    agent: str(g["agent"]),
    definition: { name: str(def["name"], str(g["agent"])), layer: text(def["layer"]), path: text(def["path"]), description: text(def["description"]) },
    brief: Object.fromEntries(partsOf(g["brief"], BRIEF_PARTS)),
    tools: list(g["tools"]).map((t) => ({ name: str(t["name"]), permission: str(t["permission"]) })),
    budgetShare: num(g["budget_share"]),
    depth: num(g["depth"]),
    maxDepth: num(g["max_depth"]),
    agents: list(g["agents"]).map((a) => ({ name: str(a["name"]), description: str(a["description"]) })),
  };
}

// The per-tool rule that asked (troupe #658), as the daemon wrote it on the request.
function ruleOf(raw: unknown): { rule: string; scope: string; source: string | null } | undefined {
  if (typeof raw !== "object" || raw === null) return undefined;
  const r = raw as Record<string, unknown>;
  if (typeof r["rule"] !== "string") return undefined;
  return { rule: r["rule"], scope: str(r["scope"]), source: typeof r["source"] === "string" ? r["source"] : null };
}

function answeredOf(data: Record<string, unknown>): GateAnswered | undefined {
  const out: GateAnswered = {};
  if (typeof data["agent"] === "string") out.agent = data["agent"];
  if (typeof data["visibility"] === "string") out.visibility = data["visibility"];
  if (Array.isArray(data["teams"])) out.teams = data["teams"].filter((t): t is string => typeof t === "string");
  if (data["owner"] === "me" || data["owner"] === "team") out.owner = data["owner"];
  if (Array.isArray(data["edited"])) out.edited = data["edited"].filter((p): p is string => typeof p === "string");
  if (typeof data["reason"] === "string") out.reason = data["reason"];
  return Object.keys(out).length > 0 ? out : undefined;
}

/** The parts named in `names` that `value` carries as text, as `[name, text]` in that order. */
export function partsOf(value: unknown, names: readonly string[]): Array<[string, string]> {
  if (typeof value !== "object" || value === null) return [];
  const record = value as Record<string, unknown>;
  return names.flatMap((name): Array<[string, string]> => {
    const text = record[name];
    return typeof text === "string" && text !== "" ? [[name, text]] : [];
  });
}

function str(v: unknown, fallback = ""): string {
  return typeof v === "string" ? v : v === undefined || v === null ? fallback : String(v);
}

/** The actor's name as an entry carries it, where the event has one worth showing (troupe #931). */
function nameOf(actor: { subject?: string; [k: string]: unknown }): { authorName?: string } {
  const name = named(actor["display_name"], actor.subject);
  return name ? { authorName: name } : {};
}

function num(v: unknown): number | null {
  return typeof v === "number" && Number.isFinite(v) ? v : null;
}

/** What somebody said beside an event, after a dash, when they said anything. */
function said(v: unknown): string {
  return typeof v === "string" && v !== "" ? ` — ${v}` : "";
}

function freshLoop(id: string, max: number | null): LoopState {
  return { id, state: "running", iteration: 0, max, reason: undefined, detail: undefined, summary: undefined, iterations: undefined };
}

const LOOP_REASONS: Record<string, string> = {
  max_iterations: "it reached its limit",
  failures: "too many iterations failed in a row",
  budget: "the budget is spent and asks you first",
  requested: "stopped on request",
  cancelled: "the turn was cancelled",
  goal_cleared: "the goal was cleared",
  interrupted: "the session stopped while it ran",
  agent_done: "the agent takes no more input",
};

/**
 * The loop as `session.loop.get` answers for it, where the log has not caught up: a
 * session that stopped mid-loop wrote no `loop_stopped`, and writes `interrupted` only
 * once it is activated again, while the answer already says it is not running. Only the
 * loop the answer names: one that started since the question was asked is its own
 * events' to report.
 */
export function settleLoop(loop: LoopState | undefined, answer: LoopInfo | null | undefined): LoopState | undefined {
  if (!loop || loop.state !== "running" || !answer || answer.loop_id !== loop.id || answer.state !== "stopped") return loop;
  return {
    ...loop,
    state: "stopped",
    reason: answer.reason ?? undefined,
    detail: answer.detail ?? undefined,
    summary: answer.summary ?? undefined,
    iterations: answer.iteration,
  };
}

/**
 * How a loop ended, in the terminal client's words: the evidence when the goal is met,
 * the reason otherwise. The transcript's note and the header's line both say this.
 */
export function loopEnding(loop: LoopState): string {
  const n = loop.iterations ?? loop.iteration;
  const iterations = n === 1 ? "1 iteration" : `${n} iterations`;
  if (loop.reason === "goal_complete") return `loop done after ${iterations}: the goal is met${said(loop.summary)}`;
  return `loop stopped after ${iterations}: ${LOOP_REASONS[loop.reason ?? ""] ?? loop.reason ?? "it stopped"}${said(loop.detail)}`;
}

/**
 * What a turn cost, in the terminal client's words (its Decision 139): its model calls,
 * what was sent and billed in full (`↑`), what the provider's prompt cache served, what
 * came back, and the money — `no price` when no call was priced, and how many were not
 * when some were. The figures are worked out in whole numbers, as that client does it, so
 * the two say the same to the cent.
 */
export function turnLine(turn: TurnCost): string {
  const calls = turn.calls === 1 ? "1 call" : `${turn.calls} calls`;
  return (
    `turn: ${calls} · ↑ ${short(turn.input_tokens + turn.cache_write)} sent · ${short(turn.cache_read)} cached · ` +
    `↓ ${short(turn.output_tokens)} received · ${money(turn)}`
  );
}

function money(turn: TurnCost): string {
  if (turn.unpriced === turn.calls) return "no price";
  if (turn.unpriced === 0) return moneyWords(turn.cost_micros);
  return `${moneyWords(turn.cost_micros)}, ${turn.unpriced === 1 ? "1 call" : `${turn.unpriced} calls`} unpriced`;
}

/** A count of tokens, in thousands or millions to one decimal past a thousand. */
function short(n: number): string {
  if (n >= 1_000_000) return `${tenths(n, 1_000_000)}M`;
  if (n >= 1_000) return `${tenths(n, 1_000)}k`;
  return String(n);
}

/** `n / unit` to one decimal, rounded half up. */
function tenths(n: number, unit: number): string {
  const t = Math.floor((n * 10 + unit / 2) / unit);
  return `${Math.floor(t / 10)}.${t % 10}`;
}

/** A root's turn that `agent_failed` ended, in the transcript's words, with what it raised. */
function failedText(detail: string | undefined): string {
  return `the agent kept crashing and the session stopped${detail ? `: ${detail}` : ""}`;
}

/** `content` is a string, or a blob reference when the result ran past 16 KiB. */
function contentOf(v: unknown): string | BlobRef | undefined {
  if (v === undefined || v === null) return undefined;
  if (isBlobRef(v)) return v;
  return typeof v === "string" ? v : JSON.stringify(v);
}

/**
 * A `show` call as its card: the name, title and kind its arguments give, and the size of
 * the document they carry, which is not kept. Its `scratch_updated` may have been written
 * first, and then the card is whole at once. Arguments past 16 KiB arrive as a reference,
 * and the card waits for the event to say what they were.
 */
function showCard(base: { seq: number; agent: string[] }, d: DurableEvent, docs: ScratchDocument[]): Extract<Entry, { kind: "scratch" }> {
  const callId = str(d.data["call_id"]);
  const raw = d.data["args"];
  const args = typeof raw === "object" && raw !== null && !isBlobRef(raw) ? (raw as Record<string, unknown>) : {};
  const content = args["content"];
  const name = str(args["name"]);
  const card: Extract<Entry, { kind: "scratch" }> = {
    kind: "scratch",
    ...base,
    callId,
    name,
    title: str(args["title"]) || name,
    format: str(args["kind"]) || undefined,
    size: typeof content === "string" ? new TextEncoder().encode(content).length : undefined,
    version: undefined,
    ok: undefined,
    error: undefined,
  };
  const written = docs.find((doc) => callId !== "" && doc.call_id === callId);
  return written ? fillCard(card, written) : card;
}

/** A card as the document its call wrote says it is. */
function fillCard(card: Extract<Entry, { kind: "scratch" }>, doc: ScratchDocument): Extract<Entry, { kind: "scratch" }> {
  return { ...card, name: doc.name, title: doc.title, format: doc.kind, size: doc.size, version: doc.version };
}

function lastIndex<T>(items: T[], pred: (item: T) => boolean): number {
  for (let i = items.length - 1; i >= 0; i--) if (pred(items[i]!)) return i;
  return -1;
}

/**
 * The agent's last `finish` frame with what its `agent_done` report counted as changed. The
 * `summary` beside the report says it for the agent that delegated, ending on the
 * `read_branch` call that reads the diff, a call a person cannot make (troupe #968).
 */
function withChanged(entries: Entry[], d: DurableEvent): Entry[] {
  const report = d.data["report"];
  if (typeof report !== "object" || report === null || !("ran" in report)) return entries;
  const text = changedText((report as Record<string, unknown>)["changed"]);
  const at = findAt(entries, finishKey(d.agent), (en) => en.kind === "tool" && en.name === "finish" && samePath(en.agent, d.agent), "last");
  return at < 0 ? entries : changedAt(entries, at, (en) => (en.kind === "tool" ? { ...en, changed: text } : en));
}

// The files a count names before it says how many more there are, as the harness's own.
const LISTED = 20;

/**
 * A finish's `changed` as a person reads it: the files, the lines added and removed, and
 * under it each file, the commands not counted and what the agent said besides.
 */
export function changedText(changed: unknown): string {
  if (typeof changed !== "object" || changed === null) return "not reported";
  const c = changed as Record<string, unknown>;
  const files = Array.isArray(c["files"]) ? c["files"].filter((f): f is Record<string, unknown> => typeof f === "object" && f !== null) : [];
  const commands = num(c["commands"]) ?? 0;
  const head =
    files.length > 0
      ? `${files.length === 1 ? "1 file" : `${files.length} files`}, +${num(c["added"]) ?? 0} −${num(c["removed"]) ?? 0}`
      : commands > 0
        ? "no file through its file tools"
        : "nothing";
  const under = [
    ...files.slice(0, LISTED).map((f) => `${str(f["path"])} +${num(f["added"]) ?? 0} −${num(f["removed"]) ?? 0}${f["whole"] === true ? " (written whole)" : ""}`),
    ...(files.length > LISTED ? [`and ${files.length - LISTED} more`] : []),
    ...(commands > 0 ? [`not counted: what its ${commands === 1 ? "1 command" : `${commands} commands`} changed`] : []),
    ...(typeof c["said"] === "string" && c["said"] !== "" ? [`it says: ${c["said"]}`] : []),
  ];
  return [head, ...under].join("\n");
}

/** What a failed call answered, as a line: a reference's preview when it ran long. */
function errorOf(v: unknown): string | undefined {
  const content = contentOf(v);
  if (content === undefined) return undefined;
  return isBlobRef(content) ? (content.preview ?? undefined) : content;
}

/** A count the event gives, or nothing for one it does not. */
function count(v: unknown): number {
  return typeof v === "number" && Number.isInteger(v) && v > 0 ? v : 0;
}

/** `gateway.cost_micros`, when the gateway said one. */
function costOf(gateway: unknown): number | undefined {
  const cost = (gateway as { cost_micros?: unknown } | undefined)?.cost_micros;
  return typeof cost === "number" ? cost : undefined;
}

function usageOf(v: unknown): TokenUsage | undefined {
  if (typeof v !== "object" || v === null) return undefined;
  const u = v as Record<string, unknown>;
  return {
    input_tokens: count(u["input_tokens"]),
    cache_read: count(u["cache_read"]),
    cache_write: count(u["cache_write"]),
    output_tokens: count(u["output_tokens"]),
  };
}

function addUsage(sum: TokenUsage | undefined, more: TokenUsage | undefined): TokenUsage | undefined {
  if (!more) return sum;
  if (!sum) return more;
  return {
    input_tokens: sum.input_tokens + more.input_tokens,
    cache_read: sum.cache_read + more.cache_read,
    cache_write: sum.cache_write + more.cache_write,
    output_tokens: sum.output_tokens + more.output_tokens,
  };
}

/**
 * The context after a root model call: what the call sent is what the context holds now
 * (output comes back into it on the next call). The window stays whatever a
 * `context_status` said; a call with no usage leaves the fill as it was.
 */
function filled(was: ContextFill | undefined, usage: TokenUsage | undefined): ContextFill | undefined {
  if (!usage) return was;
  const used = usage.input_tokens + usage.cache_read + usage.cache_write;
  if (used === 0) return was;
  return { used, window: was?.window };
}

/**
 * The line under a turn the event ends, as the entries to add after the event's own: one
 * when it carries a `turn` that made a call, none for a turn that made none or a log
 * written before turns were counted.
 */
function spent(base: { seq: number; agent: string[] }, d: DurableEvent): Entry[] {
  const raw = d.data["turn"];
  const usage = usageOf(raw);
  const calls = count((raw as { calls?: unknown } | undefined)?.calls);
  if (!usage || calls === 0) return [];
  const t = raw as Record<string, unknown>;
  const turn: TurnCost = { calls, ...usage, cost_micros: count(t["cost_micros"]), unpriced: count(t["unpriced"]) };
  return [{ kind: "turn", ...base, turn, text: turnLine(turn) }];
}

/** The events that end a turn and carry what it cost as `turn`. */
const TURN_ENDS: ReadonlySet<string> = new Set(["turn_ended", "cancelled", "agent_done"]);

/**
 * The unpriced calls after an event: a root turn's end adds its `turn.unpriced`. A
 * subagent's end is left out, since its parent's turn already counts what it spent.
 */
function unpricedAfter(state: TranscriptState, d: DurableEvent): { unpriced?: number } {
  if (!TURN_ENDS.has(d.type) || !isRoot(d.agent)) return {};
  const n = count((d.data["turn"] as { unpriced?: unknown } | undefined)?.unpriced);
  return n > 0 ? { unpriced: (state.unpriced ?? 0) + n } : {};
}

/** A comment on an artifact this session published, as one line: who, on which, and what. */
function commentedText(d: DurableEvent): string {
  const artifact = (d.data["artifact"] ?? {}) as Record<string, unknown>;
  const comment = (d.data["comment"] ?? {}) as Record<string, unknown>;
  const author = (comment["author"] ?? {}) as Record<string, unknown>;
  const who = str(author["display_name"]) || str(author["subject"]) || "Somebody";
  return `${who} commented on “${str(artifact["title"]) || "an artifact"}”: ${str(comment["body"])}`;
}

/** A session given to its team or taken back, as one line: who, and who may open it now. */
function visibilityChangedText(d: DurableEvent): string {
  const who = str(d.data["by_name"]) || str(d.data["by"]) || "Its owner";
  return d.data["visibility"] === "team"
    ? `${who} gave this session to the team: everyone on it can open it`
    : `${who} took this session back from the team: only they and the people invited can open it`;
}

/** How long the session lasts, changed, as one line: what it is now and what that means. */
function lifespanChangedText(d: DurableEvent): string {
  switch (d.data["to"]) {
    case "throwaway":
      return "This session is throwaway now: it is erased a while after it goes quiet";
    case "persistent":
      return "This session is persistent now: it is kept until its owner erases it";
    default:
      return "This session is normal now: it stays until its owner erases it";
  }
}

function systemText(d: DurableEvent): string {
  switch (d.type) {
    case "session_created":
      return `session created on ${str(d.data["profile"], "?")}`;
    case "agent_started":
      return `agent started as ${str(d.data["mode"], str(d.data["profile"], "?"))}`;
    case "agent_restarted":
      return `agent restarted, replaying ${str(d.data["replayed_events"], "0")} events`;
    case "profile_switched":
      return switchedText(d);
    case "compacted": {
      const folded = foldedWords(compactionOf(d.data));
      if (d.data["reason"] === "context_overflow") return `conversation compacted, because the prompt no longer fit the model${folded}`;
      return d.data["reason"] === "manual" ? `conversation compacted, as asked with /compact${folded}` : `conversation compacted${folded}`;
    }
    case "compaction_failed":
      return `conversation not compacted: ${str(d.data["error"], "the summary did not come")}; it goes on as it was`;
    case "budget_warning":
      return `nearly out: ${str(d.data["detail"], str(d.data["dimension"], "a limit"))}`;
    case "agent_done":
      return ENDED_BY_PARENT[str(d.data["reason"])] ?? `done: ${str(d.data["reason"], "finished")}`;
    case "agent_woken":
      return WOKEN;
    case "cancelled":
      return "turn cancelled";
    case "budget_exhausted":
      return `budget exhausted (${str(d.data["limit"], "limit")})`;
    case "llm_error":
      return `model error: ${str(d.data["reason"], "unknown")}`;
    case "session_dormant":
      return "session went to sleep";
    case "session_activated":
      return "session woke on the platform";
    case "session_repository_changed":
      return repositoryChangedText(d.data);
    case "session_resumed":
      return d.data["moved"] ? "session resumed on another device" : "session resumed";
    case "fs_changed":
      return `${str(d.data["path"], "a file")} changed`;
    case "session_tainted":
      return taintedText(d);
    case "tools_unregistered":
      return unregisteredText(d);
    case "view_tool_called":
      return viewCalledText(d);
    default:
      return d.type;
  }
}

/**
 * A child in the background its parent ended (troupe Decision 853), by its `agent_done`
 * reason, in the terminal client's words.
 */
const ENDED_BY_PARENT: Record<string, string> = {
  stopped: "stopped by its parent",
  cancelled: "stopped by the cancel",
  failed: "failed past its restarts",
};

/** `agent_woken`: a root that had finished took the new input as its next turn. */
const WOKEN = "the agent had finished; new input picked the conversation back up";

/**
 * How a root agent ended that the harness wakes no more: any end but `finished` (which new
 * input resumes) and `llm_error` (a root rests on one, and the next message is a retry).
 * Input sent to one of these is dropped, with `input_after_done`.
 */
const STOPS: Record<string, string> = {
  refused: "the model refused to go on",
  output_truncated: "the model's reply was cut off at its length limit",
  empty_reply: "the model's reply came back empty",
  tool_failures: "a tool kept failing",
};

/** A budget limit's dimension, as `budget_exhausted.limit` and `budget_warning.dimension` each name it. */
const DIMENSION: Record<string, string> = {
  max_turns: "turns",
  turns: "turns",
  max_input_tokens: "input",
  input: "input",
  max_output_tokens: "output",
  output: "output",
  wall_clock: "wall",
  wall: "wall",
};

/** The ceilings a `budget_warning` or `budget_ask_started` says, kept by dimension. */
function ceilingOf(limits: Record<string, number>, d: DurableEvent): Record<string, number> {
  if (!isRoot(d.agent)) return limits;
  const dim = DIMENSION[str(d.data["dimension"])];
  const limit = d.data["limit"];
  if (!dim || typeof limit !== "number" || !Number.isFinite(limit) || limit <= 0) return limits;
  return { ...limits, [dim]: limit };
}

/** A count of tokens as a person reads it: 6M, 1.5M, 200k. */
function tokenCount(n: number): string {
  const one = (x: number): string => (Number.isInteger(x) ? String(x) : x.toFixed(1).replace(/\.0$/, ""));
  if (n >= 1_000_000) return `${one(n / 1_000_000)}M`;
  if (n >= 1_000) return `${one(n / 1_000)}k`;
  return String(n);
}

/**
 * A spent budget limit in words, with its size where the session said it: "its 30-minute
 * working limit", "its 40-turn limit", "its 6M input-token limit"; "its budget" for a limit
 * the client does not know.
 */
export function limitWords(limit: string | undefined, limits: Record<string, number> = {}): string {
  const dim = DIMENSION[limit ?? ""];
  const n = dim ? limits[dim] : undefined;
  switch (dim) {
    case "wall":
      return n ? `its ${durationWords(n, "adjective")} working limit` : "its working-time limit";
    case "turns":
      return n ? `its ${n}-turn limit` : "its turn limit";
    case "input":
      return n ? `its ${tokenCount(n)} input-token limit` : "its input-token limit";
    case "output":
      return n ? `its ${tokenCount(n)} output-token limit` : "its output-token limit";
    default:
      return "its budget";
  }
}

/**
 * Why the root agent takes no more input, as the clause after "stopped:" — "its 30-minute
 * working limit is spent" — or undefined while input still reaches it: a root that works,
 * rests, finished (input resumes it) or failed a model call (input is a retry).
 */
export function stoppedBecause(state: Pick<TranscriptState, "doneReason" | "doneLimit" | "limits">): string | undefined {
  const reason = state.doneReason;
  if (!reason || reason === "finished" || reason === "llm_error") return undefined;
  if (reason === "budget_exhausted") return `${limitWords(state.doneLimit, state.limits)} is spent`;
  return STOPS[reason] ?? `it ended ${reason.replace(/_/g, " ")}`;
}

/**
 * What the composer says in its place while the session takes no more input:
 * "This session has stopped: its 30-minute working limit is spent. Start a new session
 * to continue." Undefined while it takes input.
 */
export function stoppedSentence(state: Pick<TranscriptState, "doneReason" | "doneLimit" | "limits">): string | undefined {
  const why = stoppedBecause(state);
  return why ? `This session has stopped: ${why}. Start a new session to continue.` : undefined;
}

/** `input_after_done`: the message was dropped, why, and what to do instead. */
function notTakenText(state: TranscriptState): string {
  const why = stoppedBecause(state);
  return `Your message was not taken: the session had stopped${why ? ` (${why})` : ""}. Start a new session to continue.`;
}

/** How a child in the background ended, by the `ended` its end was handed over with. */
const ENDED: Record<string, string> = {
  finished: "finished",
  cut_short: "ended before it finished",
  stopped: "stopped by its parent",
  cancelled: "stopped by the cancel",
  interrupted: "stopped by a restart",
  failed: "failed past its restarts",
};

/** A child's end, handed to the agent that started it in the background, as the terminal client says it. */
function subagentEndText(d: DurableEvent): string {
  const path = Array.isArray(d.data["child_path"]) ? d.data["child_path"].map((p) => str(p)).join("/") : "a subagent";
  return `${path}, in the background: ${ENDED[str(d.data["ended"])] ?? "ended before it finished"}; its end reached its parent`;
}

/**
 * A person's own tools offered to the session (troupe PROTOCOL.md §8), as the terminal client
 * says it: who offered them and which, since everyone in the session is entitled to know that
 * a tool runs on somebody's machine. Who is their `display_name` where the event carries one,
 * since a provider's subject may be an opaque id, and the subject (`actor`) where not.
 */
function taintedText(d: DurableEvent): string {
  const tools = Array.isArray(d.data["tools"]) ? d.data["tools"].filter((t): t is string => typeof t === "string") : [];
  const name = d.data["display_name"];
  const who = typeof name === "string" && name !== "" ? name : str(d.data["actor"], "somebody");
  const said = `${who} offered tools that run on their own machine`;
  return tools.length ? `${said}: ${tools.join(", ")}` : said;
}

/** Why a person's tools left the session, as `tools_unregistered`'s `reason` says it. */
const LEFT: Record<string, string> = {
  disconnected: ", because their client left",
  unregistered: ", because they took their tools back",
};

/**
 * A person's own tools gone from the session (troupe #592), as the terminal client says it:
 * whose, how many and why, so a teammate watching knows what ran on somebody's machine is
 * gone. Whose is the event's person by name, else the subject the event names; a log
 * written before it said whose has neither.
 */
function unregisteredText(d: DurableEvent): string {
  const tools = Array.isArray(d.data["tools"]) ? d.data["tools"].filter((t): t is string => typeof t === "string") : [];
  const person = d.actor?.kind === "user" ? str(d.actor["display_name"], str(d.actor.subject)) : "";
  const whose = `${person || str(d.data["actor"], "somebody")}'s`;
  const reason = str(d.data["reason"]);
  const why = LEFT[reason] ?? (reason ? ` (${reason})` : "");
  if (tools.length === 1) return `${whose} tool ${tools[0]} is no longer offered to the session${why}`;
  if (tools.length === 0) return `${whose} tools are no longer offered to the session${why}`;
  return `${whose} ${tools.length} tools are no longer offered to the session${why}: ${tools.join(", ")}`;
}

/** Where an agent was read from, as `profile_switched`'s `layer` names it (troupe Decision 841). */
const SWITCHED_FROM: Record<string, string> = {
  builtin: "built in",
  bundle: "the profile's bundle",
  user: "yours",
  project: "this repository's",
};

/**
 * A switch of the agent, so the history says when the rules changed (troupe #503): from
 * which to which, where the new one was read from, that it applies from the next turn, and
 * the tools it gained and lost. A log from before Decision 841 has only the two names.
 */
function switchedText(d: DurableEvent): string {
  const layer = SWITCHED_FROM[str(d.data["layer"])];
  const names = (key: string): string[] => (Array.isArray(d.data[key]) ? (d.data[key] as unknown[]).map(String) : []);
  const removed = names("tools_removed");
  const added = names("tools_added");
  return [
    `agent ${str(d.data["from"], "?")} → ${str(d.data["to"], "?")}${layer ? ` (${layer})` : ""}, from the next turn`,
    ...(removed.length ? [`no longer holds ${removed.join(", ")}`] : []),
    ...(added.length ? [`now holds ${added.join(", ")}`] : []),
  ].join("; ");
}

const SYSTEM_TYPES = new Set([
  "budget_warning",
  "session_created",
  "agent_started",
  "agent_restarted",
  "profile_switched",
  "compacted",
  "agent_done",
  "input_after_done",
  "cancelled",
  "budget_exhausted",
  "llm_error",
  "session_dormant",
  "session_activated",
  "session_repository_changed",
  "session_resumed",
  "fs_changed",
  "session_tainted",
  "tools_unregistered",
  "view_tool_called",
]);

// A call a view made, which its person approved (troupe #1350): said, never read by the model.
function viewCalledText(d: DurableEvent): string {
  const who = d.actor?.kind === "user" ? str(d.actor["display_name"], str(d.actor.subject)) : "";
  const call = `${str(d.data["server"], "a server")}'s ${str(d.data["tool"], "tool")}`;
  const by = who ? ` (approved by ${who})` : "";
  return d.data["ok"] === false ? `a view's call of ${call} failed${by}` : `a view ran ${call}${by}`;
}

/** Add an optimistic entry for an input this client has just sent. */
export function addPending(state: TranscriptState, commandId: string, text: string): TranscriptState {
  return { ...state, pending: [...state.pending, { commandId, text, queued: false }] };
}

/** Drop an optimistic entry whose send failed. */
export function dropPending(state: TranscriptState, commandId: string): TranscriptState {
  return { ...state, pending: state.pending.filter((p) => p.commandId !== commandId) };
}

/** When a durable event was written, in milliseconds, if its `ts` says. */
function writtenAt(d: DurableEvent): number | undefined {
  const at = Date.parse(d.ts);
  return Number.isFinite(at) ? at : undefined;
}

// The entries of a replay folded at once (troupe #1274). One event folded live copies the
// list, as a state that is a value must; a replay of 40,000 events copying it once per
// event costs the square of its length. `foldMany` instead hands the fold a list of its
// own, which every event appends to and changes in place, with indexes from what an event
// looks an entry up by (its call, the person's message a delegation's brief replaces, a
// scratch card's name, a proposal's id, an agent's `finish` frame, the approvals and
// questions still open) to where the entries are. The list is frozen into the state
// `foldMany` returns, and nothing after it writes to it: a state whose entries are not the
// list being built is changed by copying.

/** The keys an entry is found by while a replay is folded. */
function keysOf(en: Entry): string[] {
  const keys: string[] = [];
  if ("callId" in en) keys.push(callKey(en.callId));
  if (en.kind === "user") keys.push(userKey(en.agent, en.text));
  if (en.kind === "delegation") keys.push(delegationKey(en.childPath, en.task));
  if (en.kind === "scratch") keys.push(scratchKey(en.name));
  if (en.kind === "proposal") keys.push(proposalKey(en.id));
  if (en.kind === "tool" && en.name === "finish") keys.push(finishKey(en.agent));
  if ((en.kind === "approval" && en.decision === undefined && !en.closed) || (en.kind === "question" && en.answer === undefined && !en.closed)) keys.push(OPEN);
  return keys;
}

// A path's key is the same for two paths `samePath` holds for; a lookup tests the entry itself.
const callKey = (id: string): string => `call\u0000${id}`;
const userKey = (agent: string[], text: string): string => `user\u0000${pathKey(agent)}\u0000${text}`;
const delegationKey = (childPath: string[], task: string): string => `delegation\u0000${pathKey(childPath)}\u0000${task}`;
const scratchKey = (name: string): string => `scratch\u0000${name}`;
const proposalKey = (id: string): string => `proposal\u0000${id}`;
const finishKey = (agent: string[]): string => `finish\u0000${pathKey(agent)}`;
/** The approvals and questions nobody has answered and nothing has closed. */
const OPEN = "open";

class Builder {
  readonly entries: Entry[] = [];
  private readonly at = new Map<string, Set<number>>();

  constructor(from: readonly Entry[]) {
    for (const en of from) this.push(en);
  }

  push(en: Entry): void {
    this.entries.push(en);
    for (const key of keysOf(en)) this.index(key).add(this.entries.length - 1);
  }

  set(i: number, en: Entry): void {
    const was = this.entries[i]!;
    if (was === en) return;
    this.entries[i] = en;
    const before = keysOf(was);
    const after = keysOf(en);
    for (const key of before) if (!after.includes(key)) this.at.get(key)?.delete(i);
    for (const key of after) if (!before.includes(key)) this.index(key).add(i);
  }

  /** An entry ahead of others, which moves every index after it: the indexes are made again. */
  insert(i: number, en: Entry): void {
    this.entries.splice(i, 0, en);
    this.at.clear();
    this.entries.forEach((e, j) => {
      for (const key of keysOf(e)) this.index(key).add(j);
    });
  }

  /** Where the entries under `key` are, in no order. */
  under(key: string): number[] {
    return [...(this.at.get(key) ?? [])];
  }

  private index(key: string): Set<number> {
    let found = this.at.get(key);
    if (!found) this.at.set(key, (found = new Set()));
    return found;
  }
}

/** The list a replay is being folded into, while `foldMany` folds it. */
let building: Builder | undefined;

const built = (entries: Entry[]): Builder | undefined => (building !== undefined && building.entries === entries ? building : undefined);

/** The entries with `more` after them. */
function added(entries: Entry[], ...more: Entry[]): Entry[] {
  const b = built(entries);
  if (!b) return [...entries, ...more];
  for (const en of more) b.push(en);
  return entries;
}

/**
 * Where the first (or last) entry `test` holds for is, of those under `key`; -1 if none.
 * `test` must hold only for entries under `key`.
 */
function findAt(entries: Entry[], key: string, test: (en: Entry) => boolean, which: "first" | "last" = "first"): number {
  const b = built(entries);
  if (!b) return which === "first" ? entries.findIndex(test) : lastIndex(entries, test);
  let found = -1;
  for (const i of b.under(key)) {
    if ((found < 0 || (which === "first" ? i < found : i > found)) && test(entries[i]!)) found = i;
  }
  return found;
}

/** Every entry under `key` as `change` makes it, which leaves any other entry as it is. */
function changed(entries: Entry[], key: string, change: (en: Entry) => Entry): Entry[] {
  const b = built(entries);
  if (!b) return entries.map(change);
  for (const i of b.under(key)) b.set(i, change(entries[i]!));
  return entries;
}

/** The entry at `i` as `change` makes it. */
function changedAt(entries: Entry[], i: number, change: (en: Entry) => Entry): Entry[] {
  const b = built(entries);
  if (!b) return entries.map((en, j) => (j === i ? change(en) : en));
  b.set(i, change(entries[i]!));
  return entries;
}

/** `en` put in at `i`, ahead of the entry there. */
function insertedAt(entries: Entry[], i: number, en: Entry): Entry[] {
  const b = built(entries);
  if (!b) return [...entries.slice(0, i), en, ...entries.slice(i)];
  b.insert(i, en);
  return entries;
}

/**
 * Fold one event into the transcript.
 *
 * Durable events arriving out of order or twice are the caller's problem — route them
 * through `SessionView`, which drops anything at or below the seq it has already seen.
 * `options.now` is the time the event arrived, which only what this client sees live
 * reads (`FoldOptions`); it is the clock's when not given.
 */
export function fold(state: TranscriptState, e: TroupeEvent, options: FoldOptions = {}): TranscriptState {
  const earlier = state.earlier;
  if (!earlier || !isDurable(e) || !ANSWERS_EARLIER.has(e.type)) return foldOne(state, e, options);
  // An answer to something the tail drew is the tail's; one to something before the
  // checkpoint waits for its page, which may not be in yet. What the tail drew is asked
  // before the answer is folded, which may change the entries in place.
  const id = str(e.data["call_id"]);
  const ours = id !== "" && findAt(state.entries, callKey(id), (en) => en.seq > earlier.through && "callId" in en && en.callId === id) >= 0;
  const next = foldOne(state, e, options);
  return ours ? next : { ...next, earlier: { ...earlier, late: [...earlier.late, e] } };
}

/** The events that change an entry already drawn, found by its call, and draw none of their own. */
const ANSWERS_EARLIER: ReadonlySet<string> = new Set([
  "tool_call_completed",
  "approval_decided",
  "approval_resolved",
  "question_answered",
  "budget_ask_answered",
  "tool_failures_ask_answered",
  "scratch_updated",
]);

/**
 * Every event in turn, as `fold` folds one: a replay folded at once, to be set once. The
 * state is the one-at-a-time fold's, in time linear in the events; its entries are frozen.
 */
export function foldMany(state: TranscriptState, events: readonly TroupeEvent[], options: FoldOptions = {}): TranscriptState {
  return foldBuilt(state, events.length, (s, i) => fold(s, events[i]!, options));
}

/** Every held event in turn, each with the time it arrived, as `foldMany` folds them. */
export function foldHeld(state: TranscriptState, held: ReadonlyArray<readonly [TroupeEvent, number]>): TranscriptState {
  return foldBuilt(state, held.length, (s, i) => fold(s, held[i]![0], { now: held[i]![1] }));
}

function foldBuilt(state: TranscriptState, count: number, step: (s: TranscriptState, i: number) => TranscriptState): TranscriptState {
  const outer = building;
  let b = new Builder(state.entries);
  building = b;
  try {
    let s: TranscriptState = { ...state, entries: b.entries };
    for (let i = 0; i < count; i++) {
      s = step(s, i);
      // An event that made a list of its own is right, only slower: the fold goes on in a
      // builder made from it.
      if (s.entries !== b.entries) {
        building = b = new Builder(s.entries);
        s = { ...s, entries: b.entries };
      }
    }
    return { ...s, entries: Object.freeze(b.entries) as Entry[] };
  } finally {
    building = outer;
  }
}

function foldOne(state: TranscriptState, e: TroupeEvent, options: FoldOptions = {}): TranscriptState {
  const now = (): number => options.now ?? Date.now();
  // The context window and what is in it, durable or not: the ring's, and nothing else's.
  if (e.type === "context_status") {
    const fill = contextStatus(e.data);
    const kept = isDurable(e) ? { ...state, lastSeq: Math.max(state.lastSeq, e.seq) } : state;
    return fill && isRoot(e.agent) ? { ...kept, context: fill } : kept;
  }
  if (!isDurable(e)) return foldEphemeral(state, e, now);

  const d = e;
  // "The laptop is back" is said until the session says something after it.
  const { laptop, ...rest } = state;
  const next: TranscriptState = {
    ...rest,
    ...(laptop && laptop.state === "away" ? { laptop } : {}),
    lastSeq: Math.max(state.lastSeq, d.seq),
    ...(d.seq === 1 ? { startedAt: writtenAt(d) } : {}),
    ...unpricedAfter(state, d),
  };
  const base = { seq: d.seq, agent: d.agent };

  switch (d.type) {
    case "input_queued": {
      const id = str(d.data["command_id"]);
      return {
        ...next,
        pending: state.pending.map((p) => (p.commandId === id ? { ...p, queued: true, text: str(d.data["text"], p.text) } : p)),
      };
    }

    // The server has taken the input; the `user_input` immediately after it carries the
    // text, so the optimistic copy stops being the one on screen here.
    case "input_accepted": {
      const id = str(d.data["command_id"]);
      return { ...next, pending: state.pending.filter((p) => p.commandId !== id) };
    }

    case "user_input": {
      // Input to the root is a turn starting, and a turn that failed before it is behind it;
      // the curtain line's words start their lists again.
      // A line somebody sent, or a loop's, starts a wait on the daemon's request too; the
      // harness's own notes to the model do not.
      const source = str(d.data["source"], "user");
      const own = !["harness", "subagent"].includes(source);
      const sentAt = own ? now() : next.curtain.sentAt;
      const started = isRoot(d.agent)
        ? {
            ...next,
            failed: undefined,
            curtain: { ...next.curtain, phases: {}, sentAt, requestAt: undefined, byteAt: undefined, turn: next.curtain.turn + (own ? 1 : 0), turnAt: own ? sentAt : next.curtain.turnAt },
          }
        : next;
      // A loop's iteration starts the agent's turn like any input, but nobody typed it:
      // the note `loop_iteration_started` left says which iteration it is, rather than
      // the words the loop gave the model, the way the terminal client says it.
      if (str(d.data["source"]) === "loop") return started;
      // The note the harness gives a model whose reply was cut or empty (troupe-remote
      // Decision 659) is not something a person typed, and is shown as what it is.
      if (str(d.data["source"]) === "harness") {
        return {
          ...started,
          entries: added(state.entries, { kind: "system", ...base, type: "harness_note", text: `the harness said: ${str(d.data["text"])}` }),
        };
      }
      // The end of a child the agent started in the background, handed to it once (troupe
      // Decision 853): whose and how it ended, in a line. What it had done is the child's own
      // `agent_done`, and its agent's next answer.
      if (str(d.data["source"]) === "subagent") {
        return { ...started, entries: added(state.entries, { kind: "system", ...base, type: "subagent_end", text: subagentEndText(d) }) };
      }
      // A subagent's first message is the brief it was handed, which its delegation has
      // already said, or will say as soon as it is written (the two race).
      const text = str(d.data["text"]);
      const at = isRoot(d.agent)
        ? -1
        : findAt(state.entries, delegationKey(d.agent, text), (en) => en.kind === "delegation" && samePath(en.childPath, d.agent) && en.task === text);
      const handed = at < 0 ? undefined : (state.entries[at] as Extract<Entry, { kind: "delegation" }>);
      return {
        ...started,
        entries: added(
          state.entries,
          handed
            ? briefOf(handed, base.seq)
            : {
                kind: "user",
                ...base,
                text,
                author: d.actor.subject,
                ...nameOf(d.actor),
                source: str(d.data["source"], "user"),
                ...(typeof d.actor["via"] === "string" ? { via: d.actor["via"] } : {}),
              },
        ),
      };
    }

    // A turn ends as a rest, and says only what it cost (troupe-remote Decision 769),
    // unless the harness ended it. `agent_failed` is a root that crashed as often as it
    // may be restarted: the turn is over, with what it raised, and the session stops after
    // it (Decision 727). Nothing more reaches the screen from that agent, so it is at rest
    // here, whatever it last said it was doing.
    // The turn is over, so nothing of it is waited on any more.
    case "turn_ended": {
      const rested = isRoot(d.agent) ? { ...next, curtain: { ...next.curtain, sentAt: undefined, requestAt: undefined, byteAt: undefined } } : next;
      if (!isRoot(d.agent) || str(d.data["reason"]) !== "agent_failed") return { ...rested, entries: added(state.entries, ...spent(base, d)) };
      const detail = str(d.data["detail"]) || undefined;
      return {
        ...rested,
        failed: { reason: "agent_failed", detail },
        agentState: { ...next.agentState, [pathKey(d.agent)]: "idle" },
        entries: added(state.entries, { kind: "system", ...base, type: "agent_failed", text: failedText(detail) }, ...spent(base, d)),
      };
    }

    // The call that wrote the summary is billed as a reply is, and is the session's spend
    // as a reply's is (troupe-remote Decision 769). A log from before it said nothing of it.
    case "compacted": {
      const cost = costOf(d.data["gateway"]);
      return {
        ...next,
        usage: addUsage(next.usage, usageOf(d.data["usage"])),
        costMicros: cost === undefined ? next.costMicros : (next.costMicros ?? 0) + cost,
        entries: added(state.entries, { kind: "system", ...base, type: d.type, text: systemText(d), compaction: compactionOf(d.data) }),
      };
    }

    // The daemon's model request went out: what is waited on now is its first byte.
    case "llm_request":
      return isRoot(d.agent) ? { ...next, curtain: { ...next.curtain, requestAt: now(), byteAt: undefined } } : next;

    case "llm_response": {
      const text = textOf(d.data["message"]);
      const cost = costOf(d.data["gateway"]);
      // The reasoning before the reply is kept where the reply lands, ahead of it: what this
      // client saw stream, with how long it took, else what the log's reply carries in its
      // reasoning blocks beside its text, which is all a replayed or
      // late-attached session has, with no time to say (troupe #659).
      const logged = isRoot(d.agent) && !state.thinking ? reasoningOf(d.data["message"]) : "";
      const thought: Entry[] =
        isRoot(d.agent) && state.thinking
          ? [{ kind: "reasoning", ...base, text: state.thinking, ms: state.thinkingAt === undefined ? undefined : Math.max(now() - state.thinkingAt, 0) }]
          : logged
            ? [{ kind: "reasoning", ...base, text: logged, ms: undefined }]
            : [];
      const entries = added(
        state.entries,
        ...thought,
        ...(text ? [{ kind: "assistant" as const, ...base, text, model: str(d.data["model"]) || undefined, costMicros: cost }] : []),
      );
      return {
        ...next,
        entries,
        // Only the root agent's stream is painted, so only it is cleared.
        streaming: isRoot(d.agent) ? "" : next.streaming,
        thinking: isRoot(d.agent) ? "" : next.thinking,
        thinkingAt: isRoot(d.agent) ? undefined : next.thinkingAt,
        curtain: isRoot(d.agent) ? heard(next.curtain, now) : next.curtain,
        error: undefined,
        costMicros: cost === undefined ? next.costMicros : (next.costMicros ?? 0) + cost,
        usage: addUsage(next.usage, usageOf(d.data["usage"])),
        context: isRoot(d.agent) ? filled(next.context, usageOf(d.data["usage"])) : next.context,
      };
    }

    // A `show` is a card for the document it wrote, not a call with the whole document in
    // its arguments (issue #472).
    case "tool_call_started":
      if (str(d.data["name"]) === "show") return { ...next, entries: added(state.entries, showCard(base, d, state.scratch)) };
      return {
        ...next,
        entries: added(state.entries, {
          kind: "tool",
          ...base,
          callId: str(d.data["call_id"]),
          name: str(d.data["name"]),
          args: d.data["args"],
          ok: undefined,
          content: undefined,
          startedAt: writtenAt(d),
          endedAt: undefined,
        }),
      };

    // The call is over, and so is an approval or a question it was still waiting for: a
    // cancel closes each call it stops with one of these, and so does a tool that timed
    // out waiting.
    case "tool_call_completed": {
      const id = str(d.data["call_id"]);
      const ok = Boolean(d.data["ok"]);
      const refused = str(d.data["refused"]) || undefined;
      const view = toolViewOf(d.data["view"]);
      const viewError = str(d.data["view_error"]) || undefined;
      const saved = savedOf(d.data["saved"]);
      return {
        ...next,
        toolCounts: countCall(next.toolCounts, d.data),
        agentFacts: withFacts(next.agentFacts, d.agent, (was) => ({ ...was, calls: was.calls + 1 })),
        entries: changed(state.entries, callKey(id), (en) =>
          en.kind === "tool" && en.callId === id
            ? { ...en, ok, content: contentOf(d.data["content"]), endedAt: writtenAt(d), ...(refused ? { refused } : {}), ...(view ? { view } : {}), ...(viewError ? { viewError } : {}), ...(saved ? { saved } : {}) }
            : en.kind === "scratch" && en.callId === id
              ? { ...en, ok, error: ok ? undefined : errorOf(d.data["content"]) }
              : (en.kind === "approval" || en.kind === "question") && en.callId === id
                ? closeUnanswered(en)
                : en,
        ),
      };
    }

    // A file the agent made for the person (troupe issue #765): a line with the file's path,
    // which the app offers to save.
    case "file_ready": {
      const path = str(d.data["path"]);
      if (!path) return next;
      const size = typeof d.data["size"] === "number" ? d.data["size"] : 0;
      const file: Entry = {
        kind: "file",
        ...base,
        path,
        size,
        hash: str(d.data["hash"]),
        title: str(d.data["title"]) || undefined,
        localPath: str(d.data["local_path"]) || undefined,
      };
      return { ...next, entries: added(state.entries, file) };
    }

    // A document written to the scratchpad (issue #472): the session's list of them, and
    // the card of the call that wrote it, which now says which write of its name it was.
    // A log whose event names no call fills the latest card for that name still waiting.
    case "scratch_updated": {
      const doc = scratchDocumentOf(d);
      if (!doc) return next;
      const waiting = doc.call_id
        ? findAt(state.entries, callKey(doc.call_id), (en) => en.kind === "scratch" && en.callId === doc.call_id)
        : findAt(state.entries, scratchKey(doc.name), (en) => en.kind === "scratch" && en.name === doc.name && en.version === undefined, "last");
      return {
        ...next,
        scratch: foldScratch(state.scratch, d),
        entries: waiting < 0 ? state.entries : changedAt(state.entries, waiting, (en) => (en.kind === "scratch" ? fillCard(en, doc) : en)),
      };
    }

    // A cancel stops the agent it reached and every agent under it, and one it took down
    // never logs another word, so an approval or a question anywhere in that subtree ends
    // here — the rule the TUI keeps. That includes the budget's and the failure guard's
    // question, which no call closes. The entry saying the turn was cancelled goes in as
    // before, and what the turn had cost under it.
    case "cancelled":
      return {
        ...next,
        entries: added(
          changed(state.entries, OPEN, (en) => ((en.kind === "approval" || en.kind === "question") && within(en.agent, d.agent) ? closeUnanswered(en) : en)),
          { kind: "system", ...base, type: d.type, text: systemText(d) },
          ...spent(base, d),
        ),
      };

    case "delegation_started": {
      const childPath = Array.isArray(d.data["child_path"]) ? d.data["child_path"].map((p) => str(p)) : [];
      const delegation: Extract<Entry, { kind: "delegation" }> = {
        kind: "delegation",
        ...base,
        callId: str(d.data["call_id"]),
        child: str(d.data["agent"]),
        childPath,
        task: str(d.data["task"]),
        brief: partsOf(d.data["brief"], BRIEF_PARTS),
        background: d.data["wait"] === false,
      };
      // The child's first message may have been written first: it is the brief, not a
      // person's turn.
      const first = findAt(state.entries, userKey(childPath, delegation.task), (en) => en.kind === "user" && samePath(en.agent, childPath) && en.text === delegation.task);
      const entries = first < 0 ? state.entries : changedAt(state.entries, first, (en) => briefOf(delegation, en.seq));
      return { ...next, entries: added(entries, delegation) };
    }

    // A question for a person. The harness's budget question rides on the same path under
    // a `budget-<n>` id with an event of its own beside it, so the entry is made from
    // whichever arrives first and the other fills it in: the harness's own event says
    // which limit, the question says the words and the options — sizes and scopes to
    // pick, and an amount can be typed (troupe-remote Decision 699). A question the
    // harness asks at the gate before a model call (the budget's, the failure guard's) is
    // still owed after a cancel ended it, and is asked again under the same id at the
    // next turn: the entry it had is open again.
    case "budget_ask_started": {
      const callId = str(d.data["call_id"]);
      const limits = ceilingOf(next.limits, d);
      if (hasQuestion(state, callId)) return { ...next, limits, entries: reopen(state.entries, callId) };
      return { ...next, limits, entries: added(state.entries, budgetQuestion(base, callId, str(d.data["detail"], "budget exhausted"), [])) };
    }

    case "question_asked": {
      const callId = str(d.data["call_id"]);
      if (callId.startsWith("budget-")) {
        const question = str(d.data["question"], "budget exhausted");
        const options = optionsOf(d.data["options"]);
        if (hasQuestion(state, callId)) return { ...next, entries: fillBudget(reopen(state.entries, callId), callId, question, options) };
        return { ...next, entries: added(state.entries, budgetQuestion(base, callId, question, options)) };
      }
      if (hasQuestion(state, callId)) return { ...next, entries: reopen(state.entries, callId) };
      const preview = d.data["preview"];
      return {
        ...next,
        entries: added(state.entries, {
          kind: "question",
          ...base,
          callId,
          question: str(d.data["question"]),
          options: optionsOf(d.data["options"]),
          multiple: d.data["multiple"] === true,
          asked: "agent",
          ...askedQuestions(d.data["questions"]),
          ...(typeof preview === "string" ? { preview } : {}),
          answer: undefined,
          closed: false,
        }),
      };
    }

    // A workspace's command that asked before it was first sent and was not (troupe
    // Decision 814): the harness's sentence says how to run it later.
    case "command_declined":
      return { ...next, entries: added(state.entries, { kind: "system", ...base, type: d.type, text: str(d.data["reason"], "the command was not sent") }) };

    // The harness's own word on its question, beside the person's answer or instead of
    // it: under `approvals: deny` nobody is asked, and the budget says `deny` and the
    // failure guard `stop` without a `question_answered`.
    case "question_answered":
    case "budget_ask_answered":
    case "tool_failures_ask_answered": {
      const callId = str(d.data["call_id"]);
      const answer = str(d.data["text"] ?? d.data["decision"]);
      const answers = answersById(d.data["answers"]);
      // A person's answer names who gave it; the harness's own word names nobody.
      const person = d.type === "question_answered" && d.actor?.kind === "user" ? d.actor : undefined;
      const by = person?.subject;
      const byName = person ? nameOf(person).authorName : undefined;
      return {
        ...next,
        entries: changed(state.entries, callKey(callId), (en) =>
          en.kind === "question" && en.callId === callId && en.answer === undefined
            ? { ...en, answer, ...answers, ...(typeof by === "string" && by !== "" ? { answeredBy: by } : {}), ...(byName ? { answeredByName: byName } : {}) }
            : en,
        ),
      };
    }

    // The agent and skill files a start found and did not read (troupe Decision 826): on a
    // pod, a working copy's that the bundle's or a built-in's name beats; in a worktree,
    // one the main checkout has not committed. Said as the terminal client says it.
    case "files_skipped":
      return { ...next, entries: added(state.entries, { kind: "system", ...base, type: d.type, text: filesSkippedText(d) }) };

    // A wake past what the agent could not read (`session.repair`): one line where the
    // skipped event was, which the log keeps; the session is awake again, so not failed.
    case "log_repaired": {
      const at = typeof d.data["at"] === "string" ? d.data["at"] : undefined;
      const line: Entry = { kind: "system", ...base, type: d.type, text: at ? `An event from ${when(at)} could not be read and was skipped` : "An event could not be read and was skipped" };
      const skipped = d.data["event"];
      const after = typeof skipped === "number" ? state.entries.findIndex((e) => e.seq > skipped) : -1;
      const entries = after < 0 ? added(state.entries, line) : insertedAt(state.entries, after, line);
      return { ...next, failed: undefined, entries };
    }

    // What a session's start found due: onboarding other tools' files, or the brief
    // (troupe Decisions 827 and 835). The harness's own sentence goes in the stream, and
    // what is due, and what the sentence was made of, is kept for the screen that asks.
    case "onboarding_suggested": {
      const reasons = Array.isArray(d.data["reasons"]) ? d.data["reasons"].filter((r): r is string => typeof r === "string") : [];
      const given = d.data["proposals"];
      const proposals: Record<string, number> = {};
      if (given && typeof given === "object" && !Array.isArray(given)) {
        for (const [kind, n] of Object.entries(given as Record<string, unknown>)) {
          const count = num(n);
          if (count !== null) proposals[kind] = count;
        }
      }
      const counts = d.data["counts"] as Record<string, unknown> | undefined;
      return {
        ...next,
        onboarding: {
          seq: d.seq,
          workspace: str(d.data["workspace"]) || undefined,
          due: str(d.data["due"]) || undefined,
          briefDue: str(d.data["brief_due"]) || undefined,
          reasons,
          proposals,
          files: num(counts?.["files"]) ?? undefined,
          onboardedVersion: num(d.data["onboarded_version"]) ?? undefined,
          onboardingVersion: num(d.data["onboarding_version"]) ?? undefined,
          briefVersion: num(d.data["brief_version"]) ?? undefined,
          surveyVersion: num(d.data["survey_version"]) ?? undefined,
        },
        entries: added(state.entries, { kind: "system", ...base, type: d.type, text: str(d.data["message"], "other tools' files are here: troupe onboard brings them in") }),
      };
    }

    // Something the configuration did to the session, said once under the root: the
    // harness's own sentence (troupe #644, an organisation's output ceiling shortened the
    // thinking).
    case "config_note":
      return {
        ...next,
        effortRound: state.effortRound + 1,
        entries: added(state.entries, { kind: "system", ...base, type: d.type, text: str(d.data["message"], "a setting was held") }),
      };

    // The organisation's memory changed while the session ran (troupe #55): a save on the
    // plane reached it, and this turn read the new versions. The harness's own sentence.
    case "memory_changed":
      return { ...next, entries: added(state.entries, { kind: "system", ...base, type: d.type, text: str(d.data["message"], "the organisation's memory changed") }) };

    // Somebody wrote a comment on an artifact this session published (troupe #62): said once,
    // with who, which artifact and what, for whoever steers the session to act on. Never input.
    case "artifact_commented":
      return { ...next, entries: added(state.entries, { kind: "system", ...base, type: d.type, text: commentedText(d) }) };

    // Its configuration moved to another bundle version (troupe #1177): its owner raised it,
    // or its version was retired. One line, and the version the panel says from now on.
    case "config_upgraded":
      return {
        ...next,
        bundleVersion: str(d.data["to"]) || next.bundleVersion,
        entries: added(state.entries, { kind: "system", ...base, type: d.type, text: upgradedText(d.data) }),
      };

    // Its owner gave the session to its team, or took it back (troupe #1169): one line, and
    // whose it is now for the head's mark.
    // What the harness offers the owner, at the root's rest: a card, once, whatever replays it.
    case "proposal_made": {
      const proposal = proposalOf(d.data);
      if (!proposal || findAt(state.entries, proposalKey(proposal.id), (e) => e.kind === "proposal" && e.id === proposal.id) >= 0) return next;
      return { ...next, entries: added(state.entries, { kind: "proposal", ...base, ...proposal }) };
    }

    // The owner's answer, once: the card becomes its line.
    case "proposal_answered": {
      const id = str(d.data["id"]);
      const decision = str(d.data["decision"]) as ProposalDecision;
      const person = d.actor?.kind === "user" ? d.actor : undefined;
      const by = person?.subject;
      const byName = typeof d.data["by_name"] === "string" ? d.data["by_name"] : person ? nameOf(person).authorName : undefined;
      const result = d.data["result"] && typeof d.data["result"] === "object" ? (d.data["result"] as ProposalResult) : undefined;
      const edited = Array.isArray(d.data["edited"]) ? d.data["edited"].filter((f): f is string => typeof f === "string") : undefined;
      return {
        ...next,
        entries: changed(state.entries, proposalKey(id), (en) =>
          en.kind === "proposal" && en.id === id && en.decision === undefined
            ? {
                ...en,
                decision,
                ...(result ? { result } : {}),
                ...(edited ? { edited } : {}),
                ...(typeof by === "string" && by !== "" ? { answeredBy: by } : {}),
                ...(byName ? { answeredByName: byName } : {}),
              }
            : en,
        ),
      };
    }

    case "session_visibility_changed": {
      const visibility = str(d.data["visibility"]) || undefined;
      return { ...next, visibility, entries: added(state.entries, { kind: "system", ...base, type: d.type, text: visibilityChangedText(d) }) };
    }

    // Its owner changed how long it lasts (troupe #1209): one line, and the word for the head.
    case "session_lifespan_changed": {
      const lifespan = str(d.data["to"]) || undefined;
      return { ...next, lifespan, entries: added(state.entries, { kind: "system", ...base, type: d.type, text: lifespanChangedText(d) }) };
    }

    // The session became sensitive (troupe #1239), once and for good: a durable line, as a
    // person's tools offered are, and the mark for the head. A second one changes nothing.
    case "session_marked_sensitive": {
      const mark = sensitiveOf(d.data);
      if (!mark || state.sensitive) return next;
      return { ...next, sensitive: mark, entries: added(state.entries, { kind: "system", ...base, type: d.type, text: sensitiveLine(mark), mark }) };
    }

    // A reply the output cap cut, or one with nothing in it (troupe-remote Decision 659).
    case "truncated":
      return { ...next, entries: added(state.entries, { kind: "system", ...base, type: d.type, text: truncatedText(d) }) };

    case "approval_requested": {
      const gate = gateOf(d.data["delegation"]);
      const publication = publicationOf(d.data["publication"]);
      const rule = ruleOf(d.data["rule"]);
      const save = saveOf(d.data["save"]);
      const cwd = d.data["cwd"];
      return {
        ...next,
        entries: added(state.entries, {
          kind: "approval",
          ...base,
          callId: str(d.data["call_id"]),
          tool: str(d.data["tool"]),
          args: d.data["args"],
          decision: undefined,
          resolvedBy: undefined,
          closed: false,
          ...(gate ? { delegation: gate } : {}),
          ...(publication ? { publication } : {}),
          ...(rule ? { rule } : {}),
          ...(save ? { save } : {}),
          ...(typeof cwd === "string" && cwd !== "" ? { cwd } : {}),
        }),
      };
    }

    case "approval_decided": {
      const id = str(d.data["call_id"]);
      const answered = answeredOf(d.data);
      const by = d.actor?.subject;
      const byName = d.actor ? nameOf(d.actor).authorName : undefined;
      return {
        ...next,
        entries: changed(state.entries, callKey(id), (en) =>
          en.kind === "approval" && en.callId === id
            ? {
                ...en,
                decision: str(d.data["decision"]),
                ...(answered && (en.delegation || en.publication) ? { answered } : {}),
                ...(typeof by === "string" && by !== "" ? { decidedBy: by } : {}),
                ...(byName ? { decidedByName: byName } : {}),
              }
            : en,
        ),
      };
    }

    // Somebody else answered first. The decision stands; this only names who made it.
    case "approval_resolved": {
      const id = str(d.data["call_id"]);
      return {
        ...next,
        entries: changed(state.entries, callKey(id), (en) =>
          en.kind === "approval" && en.callId === id ? { ...en, resolvedBy: str(d.data["resolved_by"]) } : en,
        ),
      };
    }

    case "todo_updated": {
      const items = (d.data["items"] as TodoItem[]) ?? [];
      return {
        ...next,
        todo: items,
        entries: added(state.entries, { kind: "todo", ...base, items, source: str(d.data["source"], "agent") }),
      };
    }

    // The goal (issue #59): said once in the transcript, where it happened, and kept for
    // the session's header, which shows it for as long as it is set.
    case "goal_set":
      return { ...next, goal: str(d.data["text"]), entries: added(state.entries, { kind: "system", ...base, type: d.type, text: `goal: ${str(d.data["text"])}` }) };

    // The session's own effort and temperature (the whole choice): one line for each that moved.
    case "session_effort_changed": {
      const effort = typeof d.data["effort"] === "string" ? d.data["effort"] : undefined;
      const temperature = num(d.data["temperature"]) ?? undefined;
      const said = [
        ...(effort !== state.effort ? [effort ? `Reasoning effort is now ${effort}.` : "Reasoning effort is the model's default again."] : []),
        ...(temperature !== state.temperature
          ? [temperature === undefined ? "Temperature is the model's default again." : `Temperature is now ${temperature}.`]
          : []),
      ];
      return {
        ...next,
        effort,
        temperature,
        effortRound: state.effortRound + 1,
        entries: said.reduce((entries, text) => added(entries, { kind: "system", ...base, type: d.type, text }), state.entries),
      };
    }

    case "goal_cleared":
      return { ...next, goal: undefined, entries: added(state.entries, { kind: "system", ...base, type: d.type, text: "goal cleared" }) };

    // A loop towards the goal: said in the transcript as it goes, as the terminal client
    // says it, and kept for the header — where it is while it runs, how it ended after.
    case "loop_started": {
      const max = num(d.data["max_iterations"]);
      return {
        ...next,
        loop: freshLoop(str(d.data["loop_id"]), max),
        entries: added(state.entries, { kind: "system", ...base, type: d.type, text: max ? `loop: up to ${max} iterations towards the goal` : "loop: towards the goal" }),
      };
    }

    case "loop_iteration_started": {
      const id = str(d.data["loop_id"]);
      const iteration = num(d.data["iteration"]) ?? 0;
      const loop: LoopState = { ...(state.loop?.id === id ? state.loop : freshLoop(id, null)), state: "running", iteration };
      return {
        ...next,
        loop,
        // An iteration is a turn of its own, and the curtain line's words start again.
        curtain: { ...next.curtain, phases: {}, turn: next.curtain.turn + 1, turnAt: now() },
        entries: added(state.entries, { kind: "system", ...base, type: d.type, text: `loop iteration ${iteration}${loop.max ? `/${loop.max}` : ""}` }),
      };
    }

    case "loop_iteration_finished":
      if (d.data["outcome"] !== "failed") return next;
      return {
        ...next,
        entries: added(state.entries, { kind: "system", ...base, type: d.type, text: `loop iteration ${str(d.data["iteration"], "?")} failed${said(d.data["detail"])}` }),
      };

    case "loop_stopped": {
      const id = str(d.data["loop_id"]);
      const loop: LoopState = {
        ...(state.loop?.id === id ? state.loop : freshLoop(id, null)),
        state: "stopped",
        reason: str(d.data["reason"]) || undefined,
        detail: str(d.data["detail"]) || undefined,
        summary: str(d.data["summary"]) || undefined,
        iterations: num(d.data["iterations"]) ?? undefined,
      };
      return { ...next, loop, entries: added(state.entries, { kind: "system", ...base, type: d.type, text: loopEnding(loop) }) };
    }

    case "session_created":
      return {
        ...next,
        profile: str(d.data["profile"]) || next.profile,
        bundleVersion: str(d.data["bundle_version"]) || next.bundleVersion,
        lifespan: str(d.data["lifespan"]) || next.lifespan,
        entries: added(state.entries, { kind: "system", ...base, type: d.type, text: systemText(d) }),
      };

    case "agent_started":
      return {
        ...next,
        bundleVersion: str(d.data["bundle_version"]) || next.bundleVersion,
        doneReason: isRoot(d.agent) ? undefined : next.doneReason,
        doneLimit: isRoot(d.agent) ? undefined : next.doneLimit,
        entries: added(state.entries, { kind: "system", ...base, type: d.type, text: systemText(d) }),
      };

    case "profile_switched":
      return {
        ...next,
        profile: str(d.data["to"]) || next.profile,
        effortRound: state.effortRound + 1,
        entries: added(state.entries, { kind: "system", ...base, type: d.type, text: systemText(d) }),
      };

    // The session is finished when its root agent is: a subagent reporting, or one a
    // restore ended `interrupted`, is its own agent's state and a note, and nothing more.
    // Either says what its last turn cost, a subagent's being its whole task. Its report's
    // count of what changed goes to its `finish` frame.
    case "agent_done":
      return {
        ...next,
        doneReason: isRoot(d.agent) ? str(d.data["reason"], "finished") : next.doneReason,
        doneLimit: isRoot(d.agent) ? str(d.data["limit"]) || undefined : next.doneLimit,
        agentState: { ...next.agentState, [pathKey(d.agent)]: "done" },
        agentFacts: withFacts(next.agentFacts, d.agent, (was) => ({ ...was, ended: str(d.data["reason"], "finished") })),
        entries: added(withChanged(state.entries, d), { kind: "system", ...base, type: d.type, text: systemText(d) }, ...spent(base, d)),
      };

    // The limit a budget stop ran into, where the `agent_done` before it did not name it.
    case "budget_exhausted":
      return {
        ...next,
        doneLimit: isRoot(d.agent) ? next.doneLimit || str(d.data["limit"]) || undefined : next.doneLimit,
        entries: added(state.entries, { kind: "system", ...base, type: d.type, text: systemText(d) }),
      };

    case "budget_warning":
      return {
        ...next,
        limits: ceilingOf(next.limits, d),
        entries: added(state.entries, { kind: "system", ...base, type: d.type, text: systemText(d) }),
      };

    // A root that had finished took new input as a turn: it is no longer done. The line
    // says so; it is the only event that does.
    case "agent_woken":
      return {
        ...next,
        doneReason: isRoot(d.agent) ? undefined : next.doneReason,
        doneLimit: isRoot(d.agent) ? undefined : next.doneLimit,
        entries: added(state.entries, { kind: "system", ...base, type: d.type, text: WOKEN }),
      };

    // Input a done agent did not take: dropped, and said so with why and what to do, from
    // how the root ended. Never the picked-up sentence, which is `agent_woken`'s.
    case "input_after_done":
      return {
        ...next,
        entries: added(state.entries, { kind: "system", ...base, type: d.type, text: notTakenText(next) }),
      };

    case "llm_error": {
      const lookup = callLookupOf(d.data);
      return {
        ...next,
        curtain: isRoot(d.agent) ? heard(next.curtain, now) : next.curtain,
        error: str(d.data["reason"], "model error"),
        entries: added(state.entries, { kind: "system", ...base, type: d.type, text: systemText(d), ...(lookup && { lookup }) }),
      };
    }

    // A summary that never came, and what its call had used (troupe #1050). One /compact
    // asked for is said by the `llm_error` after it; the harness's own is said here, since
    // the conversation goes on as it was.
    case "compaction_failed": {
      const stopped = (d.data["stopped"] ?? {}) as Record<string, unknown>;
      const cost = costOf(stopped["gateway"]);
      const counted = {
        ...next,
        usage: addUsage(next.usage, usageOf(stopped["usage"])),
        costMicros: cost === undefined ? next.costMicros : (next.costMicros ?? 0) + cost,
      };
      // One cut off and asked again (troupe #1273) is not over: a `compacted`, or another
      // of these, says how it ended.
      if (d.data["reason"] === "manual" || d.data["asked_again"] === true) return counted;
      return { ...counted, entries: added(state.entries, { kind: "system", ...base, type: d.type, text: systemText(d) }) };
    }

    default:
      if (!SYSTEM_TYPES.has(d.type)) return next;
      return { ...next, entries: added(state.entries, { kind: "system", ...base, type: d.type, text: systemText(d) }) };
  }
}

const PHASES: readonly string[] = ["thinking", "acting", "compacting"];

/** The first byte back from the request on the wire; a later byte of the same answer changes nothing. */
function heard(curtain: CurtainState, now: () => number): CurtainState {
  if (curtain.requestAt === undefined) return curtain;
  if (curtain.byteAt !== undefined && curtain.byteAt >= curtain.requestAt) return curtain;
  return { ...curtain, byteAt: now() };
}

function foldEphemeral(state: TranscriptState, e: TroupeEvent, now: () => number): TranscriptState {
  switch (e.type) {
    // The plane, of a laptop's session it relays: the laptop went, and is back.
    case "offer_paused": {
      const since = e.data["since"];
      return { ...state, laptop: { state: "away", reason: str(e.data["reason"], "offline"), since: typeof since === "string" ? since : undefined } };
    }
    case "offer_resumed":
      return { ...state, laptop: { state: "back" } };
    case "llm_delta": {
      if (!isRoot(e.agent)) return state; // a subagent's stream is not what is on screen
      const d = e.data as LlmDeltaData;
      const text = str(d.text ?? d.fragment);
      // Two spellings of the model's thinking: Anthropic's, and the daemon's own
      // (`reasoning`, troupe-remote Decision 658).
      const curtain = heard(state.curtain, now);
      if (d.kind === "thinking" || d.kind === "reasoning") {
        return { ...state, curtain, thinking: state.thinking + text, thinkingAt: state.thinking === "" ? now() : state.thinkingAt };
      }
      if (d.kind === "text") return { ...state, curtain, streaming: state.streaming + text };
      return state;
    }
    case "agent_state": {
      const path = pathKey(e.agent);
      const to = str(e.data["state"], "idle");
      const agentState = { ...state.agentState, [path]: to };
      // The root agent doing something else is a phase of its turn, counted by kind for
      // the curtain line, and the time it says starts again.
      if (path !== "" || state.agentState[""] === to) return { ...state, agentState };
      const phases = PHASES.includes(to) ? { ...state.curtain.phases, [to]: (state.curtain.phases[to as CurtainPhase] ?? 0) + 1 } : state.curtain.phases;
      return { ...state, agentState, curtain: { ...state.curtain, phases, since: now() } };
    }
    case "presence": {
      // A whole list, where a server sends one; otherwise one person's news, as a daemon
      // and a pod say it: who, doing what, and through what. Somebody who left is kept as
      // `left`, so a list drawn from elsewhere can be told they went.
      const members = e.data["members"];
      if (Array.isArray(members)) return { ...state, presence: members as PresenceMember[] };
      const subject = e.data["subject"];
      if (typeof subject !== "string") return state;
      // One person attached twice through the same door (two windows, two terminals) is
      // one entry, counted: each `joined` is one more attachment and each `left` one fewer,
      // and they have left only when the last goes. Somebody first heard doing something
      // was attached before this view was, once as far as it knows.
      const via = typeof e.data["via"] === "string" ? e.data["via"] : undefined;
      const said = str(e.data["state"], "viewing");
      const was = state.presence.find((p) => p.subject === subject && p.via === via);
      const held = was && was.state !== "left" ? (was.attached ?? 1) : 0;
      const attached = said === "joined" ? held + 1 : said === "left" ? Math.max(held - 1, 0) : Math.max(held, 1);
      const next: PresenceMember = {
        subject,
        ...(typeof e.data["display_name"] === "string" ? { display_name: e.data["display_name"] } : {}),
        state: said === "left" && attached > 0 ? (was?.state ?? "viewing") : said,
        attached,
        ...(via ? { via } : {}),
      };
      const rest = state.presence.filter((p) => p !== was);
      return { ...state, presence: [...rest, next] };
    }
    default:
      return state;
  }
}

/** The root agent's state, which is what a session header shows. */
export function rootState(state: TranscriptState): string {
  return state.agentState[""] ?? "idle";
}

/** Whether the root agent is working, and a composer should say so. */
export function isBusy(state: TranscriptState): boolean {
  return ["thinking", "acting", "compacting", "busy"].includes(rootState(state));
}

/** Approvals in this transcript nobody has answered yet, and that are still waiting. */
export function openApprovals(state: TranscriptState): Extract<Entry, { kind: "approval" }>[] {
  return state.entries.filter((e): e is Extract<Entry, { kind: "approval" }> => e.kind === "approval" && e.decision === undefined && !e.closed);
}

/** Questions in this transcript nobody has answered yet, and that are still waiting — the agent's and the harness's. */
export function openQuestions(state: TranscriptState): Extract<Entry, { kind: "question" }>[] {
  return state.entries.filter((e): e is Extract<Entry, { kind: "question" }> => e.kind === "question" && e.answer === undefined && !e.closed);
}

/**
 * Whether a person is being waited on: an open approval or question, or a root agent
 * that says it is `waiting` — which is the daemon's word for the budget question.
 */
export function needsYou(state: TranscriptState): boolean {
  return rootState(state) === "waiting" || openApprovals(state).length > 0 || openQuestions(state).length > 0;
}

/**
 * The answers a daemon from before the question carried its options listened for, in
 * case a budget question arrives with none (troupe-remote Decisions 660 and 687).
 */
export const LEGACY_BUDGET_OPTIONS: QuestionOption[] = [
  { label: "allow", description: "one more slice: the same budget again, then ask again" },
  { label: "always", description: "lift this limit for the rest of the session; the others still ask" },
  { label: "deny", description: "stop here" },
];

/** An approval or a question that ended without an answer. One somebody answered stays as it was. */
function closeUnanswered(en: Extract<Entry, { kind: "approval" | "question" }>): Entry {
  if (en.kind === "approval") return en.decision === undefined ? { ...en, closed: true } : en;
  return en.answer === undefined ? { ...en, closed: true } : en;
}

function hasQuestion(state: TranscriptState, callId: string): boolean {
  return findAt(state.entries, callKey(callId), (en) => en.kind === "question" && en.callId === callId) >= 0;
}

/** The question under `callId` asked again: open, unless somebody has answered it. */
function reopen(entries: Entry[], callId: string): Entry[] {
  return changed(entries, callKey(callId), (en) => (en.kind === "question" && en.callId === callId && en.closed && en.answer === undefined ? { ...en, closed: false } : en));
}

function budgetQuestion(base: { seq: number; agent: string[] }, callId: string, question: string, options: QuestionOption[]): Entry {
  return { kind: "question", ...base, callId, question, options, multiple: false, asked: "budget", answer: undefined, closed: false };
}

/** The budget question's own words and options, once the question it rides on arrives. */
function fillBudget(entries: Entry[], callId: string, question: string, options: QuestionOption[]): Entry[] {
  return changed(entries, callKey(callId), (en) => (en.kind === "question" && en.callId === callId && en.asked === "budget" ? { ...en, question, options } : en));
}

/** `questions` off a `question_asked`, or nothing where any of them is not one. */
function askedQuestions(v: unknown): { questions?: AskedQuestion[] } {
  if (!Array.isArray(v) || v.length === 0) return {};
  const questions = v.flatMap((o): AskedQuestion[] => {
    const q = typeof o === "object" && o !== null ? (o as Record<string, unknown>) : {};
    const { id, question } = q;
    if (typeof id !== "string" || typeof question !== "string") return [];
    return [{ id, question, options: optionsOf(q["options"]), multiple: q["multiple"] === true, required: q["required"] !== false }];
  });
  return questions.length === v.length ? { questions } : {};
}

function answersById(v: unknown): { answers?: Record<string, string> } {
  if (typeof v !== "object" || v === null || Array.isArray(v)) return {};
  const answers = Object.entries(v).filter((e): e is [string, string] => typeof e[1] === "string");
  return { answers: Object.fromEntries(answers) };
}

function optionsOf(v: unknown): QuestionOption[] {
  if (!Array.isArray(v)) return [];
  return v.flatMap((o): QuestionOption[] => {
    if (typeof o === "string") return [{ label: o, description: null }];
    if (typeof o === "object" && o !== null && typeof (o as { label?: unknown }).label === "string") {
      const description = (o as { description?: unknown }).description;
      return [{ label: (o as { label: string }).label, description: typeof description === "string" ? description : null }];
    }
    return [];
  });
}

/**
 * How many of each kind, then each reason once with the files it covers: a worktree's one
 * reason fits every file, while a pod's names the file it is about. An empty list says the
 * files listed before are read now, or gone.
 */
function filesSkippedText(d: DurableEvent): string {
  const files = (Array.isArray(d.data["files"]) ? d.data["files"] : []).filter((f): f is Record<string, unknown> => typeof f === "object" && f !== null);
  if (files.length === 0) return "no agent or skill file is skipped now";
  const kindOf = (f: Record<string, unknown>) => str(f["kind"], "file");
  const reasonOf = (f: Record<string, unknown>) => str(f["reason"], "not read");
  const kinds = [...new Set(files.map(kindOf))].map((kind) => {
    const n = files.filter((f) => kindOf(f) === kind).length;
    return n === 1 ? `1 ${kind}` : `${n} ${kind}s`;
  });
  const counted = kinds.length === 1 ? kinds[0]! : `${kinds.slice(0, -1).join(", ")} and ${kinds.at(-1)!}`;
  const reasons = [...new Set(files.map(reasonOf))].map(
    (reason) =>
      `${files
        .filter((f) => reasonOf(f) === reason)
        .map((f) => `${kindOf(f)} ${str(f["name"])} (${str(f["path"])})`)
        .join(", ")}: ${reason}`,
  );
  return `${counted} not read here: ${reasons.join("; ")}`;
}

function truncatedText(d: DurableEvent): string {
  const what = d.data["reason"] === "empty" ? "the reply had no text and no tool call" : "the reply was cut at the output cap";
  if (d.data["final"] === true) return `${what}; giving up`;
  if (typeof d.data["calls"] === "number") return `${what}; ${d.data["calls"]} tool call(s) answered with an error`;
  if (typeof d.data["note"] === "string") return `${what}; asking again`;
  return what;
}
