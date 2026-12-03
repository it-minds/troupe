// The backstage's Tools pane (troupe #1380): each tool the session's agents called and each
// skill they read, with how many times, over the whole session. The numbers are the
// harness's, folded into the checkpoint the view opened from and counted on from the calls
// after it the same way (`@troupe/client`'s `countCall`), so a view attached late says what
// one that followed from the first turn says; they rise as calls end.

import type { JSX } from "react";
import { callWords, countWords, countedWords, skillRows, toolGroups } from "@troupe/client";
import type { ToolCounts, ToolRow } from "@troupe/client";

function Row({ title, label, words, failed, mono }: { title?: string | undefined; label: string; words: string; failed: number; mono: boolean }): JSX.Element {
  return (
    <li title={title}>
      <span className={mono ? "mono tool-name" : "tool-name"}>{label}</span>
      <span className="tool-count">
        {words}
        {failed > 0 && <span className="tool-failed"> · {failed} failed</span>}
      </span>
    </li>
  );
}

function Rows({ rows }: { rows: ToolRow[] }): JSX.Element {
  return (
    <ul className="tool-counts">
      {rows.map((r) => (
        <Row key={r.name} title={r.name !== r.label ? r.name : undefined} label={r.label} words={callWords({ calls: r.calls })} failed={r.failed} mono />
      ))}
    </ul>
  );
}

export function Tools({ counts }: { counts: ToolCounts }): JSX.Element {
  const groups = toolGroups(counts);
  const skills = skillRows(counts);
  if (groups.length === 0)
    return (
      <>
        <p className="note">No tool called yet.</p>
        {counts.after !== undefined && <p className="note">{countedWords(counts)}</p>}
      </>
    );
  return (
    <>
      <p className="note">{countedWords(counts)}</p>
      {groups.map((g) =>
        g.server === null ? (
          <Rows key="" rows={g.rows} />
        ) : (
          <div key={g.server} className="tool-group">
            <h4>
              MCP server <span className="mono">{g.server}</span> · {callWords({ calls: g.calls })}
            </h4>
            <Rows rows={g.rows} />
          </div>
        ),
      )}
      {skills.length > 0 && (
        <div className="tool-group">
          <h4>Skills read</h4>
          <ul className="tool-counts">
            {skills.map((s) => (
              <Row key={s.name} label={s.name} words={countWords(s.calls, "read")} failed={0} mono={false} />
            ))}
          </ul>
        </div>
      )}
    </>
  );
}
