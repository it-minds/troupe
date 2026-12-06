// What a session's prompt is read from, layer by layer (troupe #55), in the order the
// prompt reads them, nearer later: the agent's own definition, the organisation's
// instructions, a team's, a worker profile's chain, the person's own on the plane and in
// their own file, the repository's files and its `.troupe/memory.md`, and the skills its
// agents read. Each row says its version and when the session picks up a change to it.
//
// Nothing is edited here. The person's own instructions on the plane are read and changed
// in the app's Memory view, which their row links to; the organisation's, a team's and a
// profile's are changed in the console, the files in the repository and the person's config
// directory. The session answers `context.get`, on a pod over its own connection with the
// documents its activation carried. A save on the plane reaches the running session at its
// next turn, which says so in the transcript (`memory_changed`); the pane reads the layers
// again then, and when this computer's settings change. The terminal UI's `/context` says
// the same in a line.

import { useEffect, useMemo, useState } from "react";
import type { JSX } from "react";
import { NEXT_TURN, errorText, instructionLayers } from "@troupe/client";
import type { DaemonClient, InstructionRow, InstructionsContext, SessionView } from "@troupe/client";
import { Loading, Table } from "./bits";

/** The rows whose "what" is words rather than a path: a memory document's label, the skills. */
const WORDED: ReadonlySet<string> = new Set(["organisation", "team", "profile", "person", "skills"]);

/** The person's own row, where none of theirs is listed: what they would write is still theirs. */
const NONE_OF_YOURS: InstructionRow = {
  layer: "person",
  heading: "Yours",
  what: "none yet",
  path: null,
  source: "",
  version: "",
  read: NEXT_TURN,
  inForce: true,
  note: "",
};

export function Instructions({
  view,
  daemon,
  onOpenMemory,
  agent,
  skills,
}: {
  view: SessionView | null;
  daemon: DaemonClient | null;
  /** The app's Memory view, where the person's own instructions on the plane are read and changed. */
  onOpenMemory?: (() => void) | undefined;
  /** The session's agent, where the session says which. */
  agent: string | null;
  /** The skills its agents read, each with how many times, as the Tools pane counts them. */
  skills: ReadonlyArray<{ name: string; calls: number }>;
}): JSX.Element {
  const [error, setError] = useState<string | null>(null);
  const [context, setContext] = useState<InstructionsContext | null>(null);

  useEffect(() => {
    if (!view) return;
    let live = true;
    const read = (): void => {
      view
        .context()
        .then((c) => {
          if (!live) return;
          setError(null);
          setContext(c);
        })
        .catch((e: unknown) => live && setError(errorText(e)));
    };
    read();
    const stopEvents = view.listen((e) => {
      if (e.type === "memory_changed") read();
    });
    const stopConfig = daemon ? daemon.onConfigChanged(read) : () => {};
    return () => {
      live = false;
      stopEvents();
      stopConfig();
    };
  }, [view, daemon]);

  const rows = useMemo(() => {
    if (!context) return null;
    const layered = instructionLayers(context, { agent, skills });
    if (layered.some((r) => r.heading === "Yours")) return layered;
    // The person's own instructions are always a row, saying where they are changed: where
    // none are listed, theirs comes where it would, before the repository's.
    const at = layered.findIndex((r) => r.layer === "repository" || r.layer === "brief" || r.layer === "skills");
    return [...layered.slice(0, at), NONE_OF_YOURS, ...layered.slice(at)];
  }, [context, agent, skills]);

  if (error) return <p className="note">The session did not say what its instructions are read from: {error}</p>;
  if (!rows) return <Loading what="Reading what the session's instructions are read from…" />;

  const firstYours = rows.findIndex((r) => r.heading === "Yours");

  return (
    <>
      <p className="muted micro">In the order the prompt reads them; where two disagree, the later one wins. Read says when the session picks up a change.</p>
      <div className="instruction-layers">
        <Table head={["Layer", "What", "Version", "Read"]}>
          {rows.map((r, i) => (
            <tr key={`${r.layer}-${r.what}-${i}`} className={r.inForce ? undefined : "muted"}>
              <td>{r.heading}</td>
              <td>
                {/* A file's path is a token, set in code, its whole path in the title; a document's label is words. */}
                {WORDED.has(r.layer) || r === NONE_OF_YOURS || (r.layer === "agent" && agent === null) ? r.what : <code title={r.path ?? undefined}>{r.what}</code>}
                {r.note && <div className="micro muted">{r.note}</div>}
                {i === firstYours && (
                  <div className="micro muted">
                    {daemon && onOpenMemory ? (
                      <>
                        Your own instructions on the plane are read and changed in Memory.{" "}
                        <button type="button" className="link" onClick={onOpenMemory}>
                          Open Memory
                        </button>
                      </>
                    ) : (
                      "Your own instructions on the plane are changed in Memory in the Troupe app, or with troupe memory --edit."
                    )}
                  </div>
                )}
              </td>
              <td className="mono">{r.version}</td>
              <td>{r.read}</td>
            </tr>
          ))}
        </Table>
      </div>
    </>
  );
}
