// A pod session parked because its pod would not run it as its agent (troupe #1267), in the
// composer's place, under the banner that says which agent is gone: for its owner, the agents
// its profile offers now, one press each to move it there. Moved, it is asleep, and the
// screen opens it as any session; a refusal is said here.

import { useState } from "react";
import type { JSX } from "react";
import { moveAsk, moveRefusal } from "@troupe/client";
import type { AuthSession, Parked } from "@troupe/client";
import { useProfiles } from "../hooks";

export function ParkedPanel({
  parked,
  owner,
  auth,
  onMove,
}: {
  parked: Parked;
  /** Whether the person is its owner, who alone moves it. */
  owner: boolean;
  auth: AuthSession | null;
  /** Move it to this agent; rejects with the plane's refusal. Absent where nothing can move it from here. */
  onMove?: ((agent: string) => Promise<void>) | undefined;
}): JSX.Element {
  const mayMove = owner && Boolean(onMove);
  const { profiles, error: unlisted } = useProfiles(mayMove ? auth : null);
  const [moving, setMoving] = useState<string | null>(null);
  const [refused, setRefused] = useState<string | null>(null);
  const listed = profiles.find((p) => p.name === parked.profile);
  const offered = listed?.agents ?? [];

  const move = async (agent: string): Promise<void> => {
    if (!onMove) return;
    setMoving(agent);
    setRefused(null);
    try {
      // Moved, the row is asleep and this panel gives way to the screen that opens it.
      await onMove(agent);
    } catch (e) {
      setRefused(moveRefusal(e));
    } finally {
      setMoving(null);
    }
  };

  return (
    <div className="instead stopped" role="status">
      <p>{moveAsk(parked, mayMove)}</p>
      {mayMove && offered.length > 0 && (
        <div className="actions" role="group" aria-label="Move it to another agent">
          {offered.map((agent) => (
            <button key={agent} type="button" disabled={moving !== null} onClick={() => void move(agent)}>
              {moving === agent ? `Moving to ${agent}` : `Move to ${agent}`}
            </button>
          ))}
        </div>
      )}
      {mayMove && listed && offered.length === 0 && <p className="muted">{listed.name} offers no agent it could run as.</p>}
      {mayMove && unlisted && <p className="muted">The agents it offers could not be read: {unlisted}</p>}
      {refused && <p>{refused}</p>}
    </div>
  );
}
