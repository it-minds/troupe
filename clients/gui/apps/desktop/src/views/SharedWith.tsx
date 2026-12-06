// The backstage's Shared with tab (troupe #1470): everyone who may open the session, in one
// table, with what each may do and through what. The owner; the team, where the session
// opens for one (for its owner, Only me again, and on one that is theirs alone, Give it to
// the team); each person invited by name, with who invited them and when, and for the
// owner Change and Remove. Under it, what each level lets a person do, in the words of
// the sharing guide. Nobody else opens a session: a platform administrator is not given
// one they were not invited to, so there is no row for administrators.
//
// The head's Invite is still the way somebody is added; this is where they are listed.

import { useState } from "react";
import type { JSX } from "react";
import { giveLine, inviteRefusal, nameOrSubject, personName, TAKE_BACK_LINE, teamWords, waitingSentence } from "@troupe/client";
import type { FleetRow, Invitee, InviteRole } from "@troupe/client";
import type { Inviting } from "./Invites";
import { invitesOwner } from "./Invites";
import { Table, When } from "./bits";

/** What each level lets a person do, as the sharing guide says it. */
export const LEVELS: ReadonlyArray<{ word: string; line: string }> = [
  { word: "Follow", line: "Reads the transcript as it happens, and nothing else." },
  { word: "Steer", line: "Sends prompts, answers approvals and questions, stops a turn and switches the agent." },
  {
    word: "Own",
    line: "Steers it, and alone gives it to the team or takes it back, renames it, archives it, says how long it lasts and erases it. The owner invites, and on a pod session an administrator of its team may too.",
  },
];

/** What an invitation lets a person do, in the table's words. */
function canWords(role: InviteRole, kind: FleetRow["kind"]): string {
  if (role !== "control") return "follow it";
  // A private session is steered only while its owner offers it from elsewhere.
  return kind === "private" ? "steer it while it is offered" : "steer it";
}

export function SharedWith({
  row,
  self,
  ownerName,
  invites,
  reach,
  onChanged,
  visibility,
  team,
  onShare,
  onWaiting,
}: {
  row: FleetRow;
  self: string | undefined;
  /** Who owns it, as the session card says it: "you", or their name. */
  ownerName: string;
  invites: Invitee[];
  /** Where invitations are changed and taken back; null where the session has none. */
  reach: Inviting | null;
  /** An invitation was changed or taken back: read them again. */
  onChanged: () => void;
  /** Whom a pod session opens for: `team` or `private`. */
  visibility: string | undefined;
  team: string | null;
  /** Give it to the team or take it back: its owner's alone. */
  onShare?: ((to: "team" | "private") => void) | undefined;
  /** A change a sensitive session's profile holds for a team administrator, said under the head. */
  onWaiting: (sentence: string) => void;
}): JSX.Element {
  const owner = invitesOwner(row);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const act = async (f: () => Promise<unknown>): Promise<void> => {
    setBusy(true);
    setError(null);
    try {
      const held = waitingSentence(await f());
      if (held) onWaiting(held);
      onChanged();
    } catch (e) {
      setError(inviteRefusal(e));
    } finally {
      setBusy(false);
    }
  };

  // Who invited somebody: you, the owner by name, another invitee by theirs, else their subject.
  const by = (subject: string): string => {
    if (subject === self) return "you";
    if (subject === row.owner) return nameOrSubject(row.owner, row.ownerName);
    const invitee = invites.find((i) => i.subject === subject);
    return invitee ? personName(invitee) : subject;
  };

  const forTeam = row.kind === "team" && visibility === "team";
  const giveable = row.kind === "team" && visibility === "private" && onShare !== undefined;

  return (
    <section className="shared-with" aria-label="Shared with">
      <Table head={["Who", "Can", "Through", ""]}>
        <tr>
          <td>{ownerName}</td>
          <td>own it</td>
          <td>started it</td>
          <td />
        </tr>
        {forTeam && (
          <tr>
            <td>everyone on {teamWords(team)}</td>
            <td>follow it, or steer it where the team lets its members steer</td>
            <td>the session opens for its team</td>
            <td>
              {onShare && (
                <button type="button" className="link" title={TAKE_BACK_LINE} onClick={() => onShare("private")}>
                  Only me again
                </button>
              )}
            </td>
          </tr>
        )}
        {giveable && (
          <tr>
            <td>{teamWords(team)}</td>
            <td>nothing yet: it opens for only you and the people you invited</td>
            <td>—</td>
            <td>
              <button type="button" className="link" title={giveLine(team)} onClick={() => onShare?.("team")}>
                Give it to {teamWords(team)}
              </button>
            </td>
          </tr>
        )}
        {invites.map((i) => {
          const other: InviteRole = i.role === "control" ? "observe" : "control";
          return (
            <tr key={i.subject}>
              <td>{personName(i)}</td>
              <td>{canWords(i.role, row.kind)}</td>
              <td>
                invited by {by(i.invited_by)}, <When iso={i.invited_at} />
              </td>
              <td>
                {owner && reach && (
                  <span className="acts">
                    <button
                      type="button"
                      className="link"
                      disabled={busy}
                      title={`Let ${personName(i)} ${canWords(other, row.kind)} instead`}
                      onClick={() => void act(() => reach.invite(i.subject, other))}
                    >
                      Change to {other === "control" ? "steer" : "follow"}
                    </button>
                    <button type="button" className="link" disabled={busy} aria-label={`Remove ${personName(i)}`} onClick={() => void act(() => reach.uninvite(i.subject))}>
                      Remove
                    </button>
                  </span>
                )}
              </td>
            </tr>
          );
        })}
      </Table>
      {invites.length === 0 && !forTeam && <p className="note">Nobody else opens it.{owner ? " Invite somebody from the head." : ""}</p>}
      {error && (
        <p className="error" role="alert">
          {error}
        </p>
      )}
      <h4>Levels</h4>
      <dl className="levels">
        {LEVELS.map((l) => (
          <div key={l.word}>
            <dt>{l.word}</dt>
            <dd>{l.line}</dd>
          </div>
        ))}
      </dl>
    </section>
  );
}
