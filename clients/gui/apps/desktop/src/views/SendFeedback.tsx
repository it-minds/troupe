// Send feedback, and Report this session: the person's own words to their team's
// administrators and the platform's, through the plane (`me.feedback.send`). The dialog
// shows what goes with the words before it goes: which app this is and its version, the
// plane's version, and for a report the session, the turn it stands at, its profile and its
// model. A sensitive session's report carries its id and the words alone, and says so.
//
// Nothing here goes anywhere but the plane; an administrator decides what, if anything,
// leaves it.

import { useEffect, useState } from "react";
import type { JSX } from "react";
import { FEEDBACK_TEXT_LIMIT, errorText, factLines, feedbackFacts, planeVersion, sendFeedback } from "@troupe/client";
import type { FeedbackFacts, PlaneAsker } from "@troupe/client";
import { shell } from "../shell";
import { Dialog } from "./bits";

/** The session a report is about, as the session knows it. */
export interface Reported {
  sessionId: string;
  /** The turn the session stands at, which the administrator opens it at. */
  seq: number;
  profile: string | null;
  model: string | null;
  sensitive: boolean;
}

/** Which app sends it: the desktop app, or the same app in a browser. */
function clientKind(): string {
  return shell() ? "desktop" : "web";
}

export function SendFeedback({ auth, about, onClose }: { auth: PlaneAsker; about?: Reported | undefined; onClose: () => void }): JSX.Element {
  const [text, setText] = useState("");
  const [plane, setPlane] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const [sent, setSent] = useState(false);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    let live = true;
    void planeVersion(auth).then((v) => live && setPlane(v));
    return () => {
      live = false;
    };
  }, [auth]);

  const sensitive = about?.sensitive ?? false;
  const facts: FeedbackFacts = feedbackFacts(
    {
      client: clientKind(),
      client_version: __TROUPE_VERSION__,
      ...(plane ? { plane_version: plane } : {}),
      ...(about?.profile ? { profile: about.profile } : {}),
      ...(about?.model ? { model: about.model } : {}),
    },
    sensitive,
  );
  const lines = factLines(facts);
  const title = about ? "Report this session" : "Send feedback";
  const tooLong = new TextEncoder().encode(text).length > FEEDBACK_TEXT_LIMIT;

  const send = async (): Promise<void> => {
    setBusy(true);
    setError(null);
    try {
      await sendFeedback(auth, { kind: about ? "session" : "general", text, facts, ...(about ? { session_id: about.sessionId, seq: about.seq } : {}) }, sensitive);
      setSent(true);
    } catch (e) {
      setError(errorText(e));
    } finally {
      setBusy(false);
    }
  };

  return (
    <Dialog label={title} onClose={onClose} className="feedback">
      <h1>{title}</h1>
      {sent ? (
        <>
          <p className="copy">Sent. Your team's administrators read it in the console; you are told here if it is raised as an issue, and when it is closed.</p>
          <div className="actions">
            <button type="button" className="primary" onClick={onClose}>
              Close
            </button>
          </div>
        </>
      ) : (
        <form
          onSubmit={(e) => {
            e.preventDefault();
            void send();
          }}
        >
          <label className="field">
            <span>{about ? "What went wrong, and what you expected" : "What you want to tell them"}</span>
            <textarea rows={8} value={text} disabled={busy} onChange={(e) => setText(e.target.value)} />
          </label>
          {tooLong && <p className="error">That is longer than a report takes; cut it to the part that matters.</p>}
          <div className="note" role="note">
            <p>Goes with your words to your team's administrators and the platform's:</p>
            <ul>
              <li>who you are</li>
              {about && (
                <li>
                  this session, <span className="mono">{about.sessionId}</span>
                  {sensitive ? "" : `, at turn ${about.seq}: they can open it where they may`}
                </li>
              )}
              {lines.map((l) => (
                <li key={l}>{l}</li>
              ))}
            </ul>
            {sensitive && <p>This session is sensitive, so only its id goes with your words: not the turn, the profile or the model, nor anything it said.</p>}
          </div>
          {error && <p className="error">{error}</p>}
          <div className="actions">
            <button type="submit" className="primary" disabled={busy || text.trim() === "" || tooLong}>
              Send
            </button>
            <button type="button" onClick={onClose}>
              Cancel
            </button>
          </div>
        </form>
      )}
    </Dialog>
  );
}
