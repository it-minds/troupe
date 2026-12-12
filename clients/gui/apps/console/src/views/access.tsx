// What every screen that shows a session's access draws with: a verdict as a chip in the
// status colours, the seven layers that decided it as a trace with the provenance line under
// it, the chain a session runs on as a strip of linked steps, and the tag that says where a
// value was read from. Small and prop-driven: the session sheet, the access check, the
// profile page and the toolkit page each hand these what the plane answered and nothing
// here reads the plane itself.
//
// The words are the plane's (`admin.session.access` writes `value`, `source` and
// `decided_by` for a reader): a layer's value and source are shown as they came, and only
// the layer's name and the mark's word are this file's.

import type { JSX, ReactNode } from "react";
import type { AccessLayer, AccessRead } from "@troupe/client";
import { when } from "./bits";
import type { StatusKind } from "./bits";

export type Verdict = "allowed" | "ask" | "refused";

/** A verdict's status: allowed runs, ask waits on a person, refused is denied. Nothing else reaches for these three. */
export const VERDICTS: Record<Verdict, { kind: StatusKind; glyph: string; word: string }> = {
  allowed: { kind: "running", glyph: "●", word: "allowed" },
  ask: { kind: "waiting", glyph: "◆", word: "ask" },
  refused: { kind: "denied", glyph: "✕", word: "refused" },
};

/** A verdict as a chip: the status's glyph, colour and word, bordered so it reads in a table cell. */
export function VerdictChip({ verdict, word }: { verdict: Verdict; word?: string }): JSX.Element {
  const v = VERDICTS[verdict];
  return (
    <span className={`status chip ${v.kind}`}>
      <span aria-hidden="true">{v.glyph}</span> {word ?? v.word}
    </span>
  );
}

/** The layers' names, in the trace's words; the plane sends the key. */
export const LAYER_WORDS: Record<AccessLayer["layer"], string> = {
  toolkit_server: "Server in toolkit",
  toolkit_tools: "Toolkit tool list",
  reach: "Network reach",
  identity: "Identity",
  agent: "Agent permission",
  rules: "Rules",
  sensitive: "Sensitive state",
};

const MARKS: Record<AccessLayer["mark"], { kind: StatusKind; glyph: string; word: string }> = {
  ok: { kind: "running", glyph: "✓", word: "allows" },
  ask: { kind: "waiting", glyph: "?", word: "asks" },
  no: { kind: "denied", glyph: "✕", word: "refuses" },
  na: { kind: "muted", glyph: "–", word: "not applicable" },
};

/** Where a value was read from, by the plane's `source`: a toolkit's version, a default, the live state, or set on the thing itself. */
export type Provenance = "here" | "toolkit" | "default" | "live";

export const PROVENANCE_WORDS: Record<Provenance, { word: string; title: string }> = {
  here: { word: "set here", title: "Set on the profile, the agent or the team it names." },
  toolkit: { word: "toolkit", title: "Read from the toolkit version it names." },
  default: { word: "default", title: "Nothing set it: the harness's own default." },
  live: { word: "live", title: "Read from the session's or the cluster's state as it stands." },
};

/** The kind a plane's source is: `toolkit v3` a toolkit's, `harness` a default, `session` and `cluster policy` live, the rest set on the thing. */
export function provenanceOf(source: string): Provenance {
  if (/^toolkit\b/.test(source)) return "toolkit";
  if (/^(harness|default)\b/.test(source)) return "default";
  if (/^(session|cluster policy|live)\b/.test(source)) return "live";
  return "here";
}

/** The plane's source as a tag, its kind on hover and as a class; a link where the caller knows the page it names. */
export function ProvenanceTag({ source, href, kind = provenanceOf(source) }: { source: string; href?: string | null; kind?: Provenance }): JSX.Element {
  const words = PROVENANCE_WORDS[kind];
  const title = `${words.word}: ${words.title}`;
  return href ? (
    <a className={`provenance mono ${kind}`} href={href} title={title}>
      {source}
    </a>
  ) : (
    <span className={`provenance mono ${kind}`} title={title}>
      {source}
    </span>
  );
}

/** What the answer was read for, in a line: the toolkit's version and hash or that none is published, the profile's generation, and when. */
export function provenanceLine(read: AccessRead): string {
  const toolkit = read.toolkit ? `toolkit v${read.toolkit.version} (${read.toolkit.hash})` : "no toolkit published on the channel";
  const generation = read.profile.generation === null ? "" : ` generation ${read.profile.generation}`;
  return `The strictest layer wins. Read for ${toolkit}, profile ${read.profile.name}${generation}, at ${when(read.at)}.`;
}

/**
 * The seven layers that decided one tool, in the plane's order: the mark, the layer, what it
 * said and where that was read from, then the provenance line. `sourceHref` turns a layer's
 * source into the page it names, where the screen knows one.
 */
export function LayerTrace({
  layers,
  read,
  label = "The layers that decided it",
  sourceHref,
}: {
  layers: AccessLayer[];
  read?: AccessRead | null;
  label?: string;
  sourceHref?: (layer: AccessLayer) => string | null | undefined;
}): JSX.Element {
  return (
    <div className="trace">
      <ol className="plain" aria-label={label}>
        {layers.map((l) => {
          const m = MARKS[l.mark] ?? MARKS.na;
          return (
            <li key={l.n} className={`layer ${l.mark}`}>
              <span className={`status mark ${m.kind}`} aria-label={m.word} title={m.word}>
                <span aria-hidden="true">{m.glyph}</span>
              </span>
              <b>
                {l.n} {LAYER_WORDS[l.layer] ?? l.layer}
              </b>
              <span className="value">{l.value}</span>
              <ProvenanceTag source={l.source} href={sourceHref?.(l) ?? null} />
            </li>
          );
        })}
      </ol>
      {read && <p className="hint">{provenanceLine(read)}</p>}
    </div>
  );
}

/** One step of the chain a session runs on: what it is, its value, the page it links to, and a note where the value is not the turn's. */
export interface ChainStep {
  label: string;
  value: ReactNode;
  href?: string | null;
  /** What the step is, on hover. */
  title?: string;
  /** Said after the value, muted: `as of now`, `behind`, `no pod holds it`. */
  note?: ReactNode;
}

/** The chain as a strip: agent, profile, toolkit, pod, host, each a link where it has a page. */
export function ChainStrip({ steps, label = "Where it runs" }: { steps: ChainStep[]; label?: string }): JSX.Element {
  return (
    <nav className="chain" aria-label={label}>
      {steps.map((s) => {
        const inner = (
          <>
            <span className="label">{s.label}</span>
            <span className="value">
              {s.value}
              {s.note !== undefined && s.note !== null && <span className="muted"> · {s.note}</span>}
            </span>
          </>
        );
        return s.href ? (
          <a key={s.label} className="step" href={s.href} title={s.title}>
            {inner}
          </a>
        ) : (
          <span key={s.label} className="step" title={s.title}>
            {inner}
          </span>
        );
      })}
    </nav>
  );
}
