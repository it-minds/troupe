// Inviting a person into a session by name (troupe #765).
//
// In a session's head, for its owner, the invitation itself: a picker of the people the
// plane knows whom the session's profile covers, observe or control. Whom it is shared
// with, and each invitation changed or taken back, are the backstage's Shared with tab
// (`SharedWith.tsx`), which reads them through `useInvites`. A pod
// session is invited at the plane, where the invitation is the session's grant made
// visible. A private session is invited through this computer's daemon, which puts the
// session's key in the invitee's own slot at the key manager, since only this computer
// holds it, and seals what follows under a new key when an invitation is taken back.
//
// And somebody else's private session they invited this person into: read here from the
// plane's sealed copy, with this person's own keys, through the daemon, since nothing the
// plane serves can open it.

import { useCallback, useEffect, useRef, useState } from "react";
import type { JSX } from "react";
import { emptyTranscript, errorText, fold, inviteRefusal, personName, removedSentence, waitingSentence, webAppOf } from "@troupe/client";
import type { AuthSession, DaemonClient, FleetRow, Invitee, InviteRole, Person, TranscriptState, TroupeEvent } from "@troupe/client";
import { copyText } from "../clipboard";
import { sessionLinkText } from "../links";
import { inviteLine } from "./Remote";
import { Dialog } from "./bits";

/** How a session's invitations are reached: the plane for a pod session, the daemon for a private one. */
export interface Inviting {
  list(): Promise<Invitee[]>;
  invite(person: string, role: InviteRole): Promise<unknown>;
  uninvite(person: string): Promise<unknown>;
}

export function inviting(row: FleetRow, auth: AuthSession | null, daemon: DaemonClient | null): Inviting | null {
  if (row.kind === "private" && daemon) {
    return {
      list: () => daemon.sessionInvites(row.id).then((r) => r.invites),
      invite: (person, role) => daemon.inviteSession(row.id, person, role),
      uninvite: (person) => daemon.uninviteSession(row.id, person),
    };
  }
  if (row.kind === "team" && auth) {
    return {
      list: () => auth.withToken((plane, token) => plane.sessionInvites(token, row.id)).then((r) => r.invites),
      invite: (subject, role) => auth.withToken((plane, token) => plane.inviteToSession(token, row.id, subject, role)),
      uninvite: (subject) => auth.withToken((plane, token) => plane.uninviteFromSession(token, row.id, subject)),
    };
  }
  return null;
}

/** Whether this person invites into the session and takes invitations back: a private session's is this computer's own; a pod session's owner is who the plane says. */
export function invitesOwner(row: FleetRow): boolean {
  return row.kind === "private" || row.yourRole === "owner";
}

/**
 * Whom a session is shared with by name (`session.invites`), read when it opens and again
 * on `reload`; empty where the session has no invitations to reach, and from a plane from
 * before #765, which lists nobody rather than failing.
 */
export function useInvites(row: FleetRow | undefined, auth: AuthSession | null, daemon: DaemonClient | null): { invites: Invitee[]; reach: Inviting | null; reload: () => void } {
  const reach = row ? inviting(row, auth, daemon) : null;
  const [invites, setInvites] = useState<Invitee[]>([]);
  const [asked, setAsked] = useState(0);
  const id = row?.id;
  const kind = row?.kind;
  useEffect(() => {
    if (!reach) return setInvites([]);
    let live = true;
    reach
      .list()
      .then((list) => live && setInvites(list))
      .catch(() => live && setInvites([]));
    return () => {
      live = false;
    };
    // The reach is made anew each draw; what it reaches is the session and the two connections.
  }, [id, kind, Boolean(auth), Boolean(daemon), asked]);
  const reload = useCallback(() => setAsked((n) => n + 1), []);
  return { invites, reach, reload };
}

/**
 * The head's share control: for the session's owner, Invite (by name, to follow or to
 * steer) and the session's link to send with it. Whom it is shared with, and taking an
 * invitation back, are the backstage's Shared with tab.
 *
 * With `dialog` it draws no buttons and is the invitation's dialog alone, opened and shut
 * by whoever holds `dialog.open`: on a phone the head has no room for the two buttons, and
 * the backstage's card has them as actions.
 */
export function InviteControl({
  auth,
  daemon,
  row,
  onWaiting,
  onChanged,
  dialog,
}: {
  auth: AuthSession | null;
  daemon: DaemonClient | null;
  row: FleetRow;
  /** Where an invitation a sensitive session holds for a team administrator is said, under the head; in place without it. */
  onWaiting?: ((sentence: string) => void) | undefined;
  /** Somebody was invited: whatever lists the invitations reads them again. */
  onChanged?: (() => void) | undefined;
  /** Held by the caller: whether the dialog is open, and how it shuts. */
  dialog?: { open: boolean; onClose: () => void } | undefined;
}): JSX.Element | null {
  const reach = inviting(row, auth, daemon);
  const owner = invitesOwner(row);
  const [invites, setInvites] = useState<Invitee[]>([]);
  const [opened, setOpened] = useState(false);
  const open = dialog ? dialog.open : opened;
  const setOpen = (on: boolean | ((was: boolean) => boolean)): void => {
    const next = typeof on === "function" ? on(open) : on;
    if (dialog) {
      if (!next) dialog.onClose();
    } else setOpened(next);
  };
  const [query, setQuery] = useState("");
  const [found, setFound] = useState<Person[]>([]);
  const [chosen, setChosen] = useState<string>("");
  const [role, setRole] = useState<InviteRole>("observe");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [waiting, setWaiting] = useState<string | null>(null);

  const load = useCallback(() => {
    if (!reach) return;
    reach
      .list()
      .then(setInvites)
      // A plane from before #765 lists nobody, which is nobody shown rather than a fault.
      .catch(() => setInvites([]));
  }, [row.id, row.kind, Boolean(auth), Boolean(daemon)]);

  useEffect(load, [load]);

  // The picker: people whose name starts with what is typed, among those the plane says
  // this session may be shared with.
  useEffect(() => {
    const q = query.trim();
    if (!open || !auth || q === "") return setFound([]);
    let live = true;
    const t = setTimeout(() => {
      auth
        .withToken((plane, token) => plane.searchPeople(token, q, row.kind === "team" ? row.id : undefined))
        .then((r) => live && setFound(r.people.filter((p) => !invites.some((i) => i.subject === p.subject))))
        .catch(() => live && setFound([]));
    }, 150);
    return () => {
      live = false;
      clearTimeout(t);
    };
  }, [auth, open, query, row.id, row.kind, invites]);

  if (!reach || !owner) return null;

  const act = async (f: () => Promise<unknown>): Promise<void> => {
    setBusy(true);
    setError(null);
    setWaiting(null);
    try {
      // A sensitive session's profile may hold the invitation for a team administrator:
      // nobody is invited yet, and the head says it waits.
      const held = waitingSentence(await f());
      if (held && onWaiting) onWaiting(held);
      else setWaiting(held);
      setOpen(false);
      setQuery("");
      setChosen("");
      load();
      onChanged?.();
    } catch (e) {
      setError(inviteRefusal(e));
    } finally {
      setBusy(false);
    }
  };

  const person = chosen || query.trim();
  const refused = error && (
    <p className="error" role="alert">
      {error}
    </p>
  );
  const close = (): void => {
    setOpen(false);
    setError(null);
  };

  return (
    <div className={dialog ? "invites held" : "invites"} role={dialog ? undefined : "group"} aria-label={dialog ? undefined : "Invite"}>
      {!dialog && (
        <>
          <button className="tab" onClick={() => setOpen((o) => !o)} aria-haspopup="dialog" aria-expanded={open} disabled={busy}>
            Invite
          </button>
          {auth && <CopySessionLink auth={auth} row={row} />}
        </>
      )}

      {open && (
        <Dialog label="Invite somebody" onClose={close} className="invite-dialog">
          <form
            className="invite-form"
            onSubmit={(e) => {
              e.preventDefault();
              if (person) void act(() => reach.invite(person, role));
            }}
          >
            <h1>Invite somebody</h1>
            <p>
              {row.kind === "private"
                ? "Invite somebody by name into this private session. Its key goes from this computer into their own slot at the key manager; the plane cannot read it. Somebody invited to steer it does so only while you offer it from elsewhere. Taking it back seals what follows under a new key they never get, and what they read before stays read."
                : "Invite somebody by name. They act under this profile's rules, and see it in their list."}
            </p>
            <label>
              Person
              <input
                value={query}
                onChange={(e) => {
                  setQuery(e.target.value);
                  setChosen("");
                }}
                placeholder="A name or an email"
              />
            </label>
            {found.length > 0 && (
              <ul className="people" aria-label="People">
                {found.map((p) => (
                  <li key={p.subject}>
                    <button
                      type="button"
                      className={chosen === p.subject ? "tab on" : "tab"}
                      onClick={() => {
                        setChosen(p.subject);
                        setQuery(personName(p));
                      }}
                    >
                      {personName(p)}
                      {p.email && p.email !== personName(p) ? ` · ${p.email}` : ""}
                    </button>
                  </li>
                ))}
              </ul>
            )}
            <label>
              They may
              <select value={role} onChange={(e) => setRole(e.target.value as InviteRole)}>
                <option value="observe">Follow it</option>
                {/* A private session is steered only while its owner offers it, which they say yes to first. */}
                <option value="control">{row.kind === "private" ? "Steer it while offered" : "Steer it"}</option>
              </select>
            </label>
            {refused}
            <div className="actions">
              <button type="button" onClick={close}>
                Cancel
              </button>
              <button type="submit" className="primary" disabled={busy || !person}>
                Invite
              </button>
            </div>
          </form>
        </Dialog>
      )}

      {!open && refused}
      {!open && waiting && (
        <p className="waiting" role="status">
          {waiting}
        </p>
      )}
    </div>
  );
}

/**
 * The link to send with an invitation: the session's `troupe://` link, under it the web app at it
 * and the console's page for it where the plane names them (`sessionLinkText`). None carries a token; each
 * opens the session for somebody who signs in and was invited.
 */
export async function copySessionLink(auth: AuthSession, row: FleetRow): Promise<string> {
  try {
    const discovery = await auth.discover().catch(() => null);
    const console = typeof discovery?.plane?.["console"] === "string" ? (discovery.plane["console"] as string) : null;
    await copyText(sessionLinkText(row.id, auth.planeUrl, { app: webAppOf(discovery), console, privateSession: row.kind === "private" }));
    return "Link copied";
  } catch (e) {
    return `Not copied: ${errorText(e)}`;
  }
}

function CopySessionLink({ auth, row }: { auth: AuthSession; row: FleetRow }): JSX.Element {
  const [said, setSaid] = useState<string | null>(null);
  const copy = async (): Promise<void> => setSaid(await copySessionLink(auth, row));
  return (
    <button className="tab" onClick={() => void copy()} title="The session's link in the app, to send with an invitation">
      {said ?? "Copy link"}
    </button>
  );
}

/** How often an open shared session is read again from its sealed copy. */
export const sealedTiming = { everyMs: 15_000 };

/**
 * Somebody else's private session, shared with this person: read from the plane's sealed
 * copy through this computer's daemon, with the keys in this person's own slot, and read
 * again while it is open. Following only; steering one goes through its owner's offer.
 */
export function InvitedSession({ daemon, row, onBack }: { daemon: DaemonClient | null; row: FleetRow; onBack: () => void }): JSX.Element {
  const [state, setState] = useState<TranscriptState>(emptyTranscript);
  const [error, setError] = useState<string | null>(null);
  const [reading, setReading] = useState(true);
  const seen = useRef(0);
  const invitation = row.invitation;

  useEffect(() => {
    if (!daemon) return;
    let live = true;
    seen.current = 0;
    setState(emptyTranscript);
    const read = (): void => {
      daemon
        .readSealed(row.id, seen.current)
        .then((r) => {
          if (!live) return;
          setError(null);
          const events = r.events as unknown as TroupeEvent[];
          for (const e of events) if (typeof e.seq === "number") seen.current = Math.max(seen.current, e.seq);
          if (events.length > 0) setState((s) => events.reduce((acc, e) => fold(acc, e, { now: Date.now() }), s));
        })
        .catch((e: unknown) => live && setError(errorText(e)))
        .finally(() => live && setReading(false));
    };
    read();
    const t = setInterval(read, sealedTiming.everyMs);
    return () => {
      live = false;
      clearInterval(t);
    };
  }, [daemon, row.id]);

  const words = state.entries.filter((e) => e.kind === "user" || e.kind === "assistant");

  return (
    <section className="session invited">
      <header className="session-head">
        <button className="tab" onClick={onBack}>
          ← Sessions
        </button>
        <h2>{row.title ?? row.id}</h2>
        {invitation && <span className="shared">{inviteLine(invitation)}</span>}
      </header>
      <p className="note">
        {invitation?.owner_name ?? row.owner ?? "Its owner"}'s private session, read on this computer from the plane's sealed copy with your own key. What
        it says is sealed as its owner's machine seals it, so the newest turn arrives once that machine has sealed it.
      </p>
      {!daemon ? (
        <p className="error" role="alert">
          Reading a shared private session needs this computer's daemon: only your own machine can open it.
        </p>
      ) : error ? (
        <p className="error" role="alert">
          {error}
        </p>
      ) : reading ? (
        <p role="status">Reading its sealed copy…</p>
      ) : null}
      <ol className="transcript" aria-label="Transcript">
        {words.map((e) => (
          <li key={e.seq} className={e.kind === "user" ? "person" : "agent"}>
            {e.kind === "user" ? <b>{e.authorName ?? e.author ?? "somebody"}: </b> : null}
            {e.text}
          </li>
        ))}
      </ol>
    </section>
  );
}

/**
 * An open session as its invitation stands: somebody else's private session is read from
 * its sealed copy, and one opened under an invitation that is then taken back closes with
 * a sentence, as soon as the plane says so over the person's watch.
 */
export function Opened({
  row,
  sessionId,
  daemon,
  onBack,
  children,
}: {
  row: FleetRow | undefined;
  sessionId: string;
  daemon: DaemonClient | null;
  onBack: () => void;
  children: JSX.Element;
}): JSX.Element {
  const invited = useRef<{ id: string; row: FleetRow } | null>(null);
  if (row?.invitation) invited.current = { id: sessionId, row };
  const was = invited.current?.id === sessionId ? invited.current.row : undefined;
  if (was && !row?.invitation) return <Uninvited row={was} onBack={onBack} />;
  if (row?.kind === "invited") return <InvitedSession daemon={daemon} row={row} onBack={onBack} />;
  return children;
}

/** What an open session says once the invitation it was opened under is taken back. */
export function Uninvited({ row, onBack }: { row: FleetRow | undefined; onBack: () => void }): JSX.Element {
  return (
    <section className="session uninvited">
      <p role="alert">{removedSentence(row?.invitation?.owner_name ?? row?.owner ?? null)}</p>
      <button className="tab" onClick={onBack}>
        ← Sessions
      </button>
    </section>
  );
}
