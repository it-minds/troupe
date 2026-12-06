// The backstage's running order, and the person's hand in it (`todo.edit`): a task still
// open is marked complete or cancelled, and one is added at the foot, as the terminal
// client's /todo does. The harness takes an edit between turns and during one, applies it
// to the list and tells the model, so the pane is editable whenever the session may be
// changed by this person; its text is the agent's, and the protocol has no edit of it.

import { useState } from "react";
import type { JSX } from "react";
import { errorText } from "@troupe/client";
import type { SubagentRow, TodoItem } from "@troupe/client";
import { Table } from "./bits";

export type TodoEdit = (action: "add" | "cancel" | "complete", params: { id?: string; content?: string }) => Promise<void>;

const OPEN = new Set(["pending", "in_progress"]);

export function Tasks({
  todo,
  subagents = [],
  onEdit,
}: {
  todo: TodoItem[];
  /** The subagents the session started, one row each (`subagentRows`). */
  subagents?: SubagentRow[];
  /** Absent where the person may only read the session. */
  onEdit?: TodoEdit | undefined;
}): JSX.Element {
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [adding, setAdding] = useState("");
  const edit = async (action: "add" | "cancel" | "complete", params: { id?: string; content?: string }): Promise<boolean> => {
    if (!onEdit) return false;
    setBusy(true);
    setError(null);
    try {
      await onEdit(action, params);
      return true;
    } catch (e) {
      setError(`It was not changed. ${errorText(e)}.`);
      return false;
    } finally {
      setBusy(false);
    }
  };

  return (
    <>
      {todo.length === 0 ? (
        <p className="note">No task list yet.</p>
      ) : (
        <ul className="tasks">
          {todo.map((t) => (
            <li key={t.id} className={t.status}>
              <span className="task-text">{t.content}</span>
              {onEdit && OPEN.has(t.status) && (
                <span className="task-acts">
                  <button type="button" className="link" disabled={busy} aria-label={`Complete: ${t.content}`} onClick={() => void edit("complete", { id: t.id })}>
                    Complete
                  </button>
                  <button type="button" className="link" disabled={busy} aria-label={`Cancel: ${t.content}`} onClick={() => void edit("cancel", { id: t.id })}>
                    Cancel
                  </button>
                </span>
              )}
            </li>
          ))}
        </ul>
      )}
      {onEdit && (
        <form
          className="task-add"
          onSubmit={(e) => {
            e.preventDefault();
            const content = adding.trim();
            if (!content) return;
            void edit("add", { content }).then((done) => done && setAdding(""));
          }}
        >
          <input
            aria-label="Add a task"
            placeholder="Add a task"
            value={adding}
            disabled={busy}
            onChange={(e) => setAdding(e.target.value)}
          />
        </form>
      )}
      {subagents.length > 0 && (
        <div className="subagents">
          <h4>Subagents</h4>
          <Table head={["Subagent", "Doing", "State", "Calls"]}>
            {subagents.map((a) => (
              <tr key={a.path}>
                <td className="mono">{a.name}</td>
                <td>
                  {a.doing === "" ? (
                    "Not known: it started before this view opened."
                  ) : (
                    <span className="subagent-doing" title={a.doing}>
                      {a.doing}
                    </span>
                  )}
                </td>
                <td>{a.state}</td>
                <td title={a.partial ? "The checkpoint this view opened from carries no count for each subagent, so only the calls since are counted." : undefined}>
                  {a.partial ? `${a.calls} since you opened` : a.calls}
                </td>
              </tr>
            ))}
          </Table>
          <p className="note">Their tool calls are in the Tools tally.</p>
        </div>
      )}
      {error && (
        <p className="note error" role="alert">
          {error}
        </p>
      )}
    </>
  );
}
