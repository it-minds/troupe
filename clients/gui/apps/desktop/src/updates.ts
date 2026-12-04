// The desktop app keeping itself current (#66, Decision 874).
//
// Two questions, asked on start and once a day after. Signed in, the plane is asked what it
// makes of this version — its `initialize`, with this app's name and version — and which
// version each kind of client should run (`askPlane`). Then the shell is asked for a
// release to move to: the version the plane recommends, or with no plane the latest, held
// to the plane's minimum and blocked list where there is one. Where a newer release than
// the recommended one says it supports the plane, the shell says which, and the person may
// take that one instead, by asking for it: the recommended one stays what is offered. The shell checks it against
// the release keys it was built with; this file decides nothing about what may be
// installed, only when to ask and what to say.
//
// The policy is the plane's word only as its own key signed it (#657): the key this
// computer pinned at sign-in, which the daemon keeps. A policy that key did not sign is
// not acted on, and said; where the plane now signs with another key, its fingerprint is
// shown beside the pinned one and the person may accept it, as an SSH host key is. The
// signed policy goes to the shell as it came, and the shell checks it again itself before
// it takes a version or where releases are from it: this file hands it no URL.
//
// When the plane's policy changes, the daemon hears it within a minute and says so
// (`config.changed`, scope `versions`), and both questions are asked again then, not only
// at the next day's round.
//
// Nothing is downloaded until the person asks, and nothing restarts until they say so
// again. Then the app waits for a turn on this computer to end, asks the daemon to stop
// between turns when its release is replaced too (`daemon.stop`), and only then has the
// shell install, which restarts the app. A team session runs on its pod whatever this
// window does, so it is not waited for.

import { useCallback, useEffect, useRef, useState } from "react";
import { askPlane, errorText, onThisComputer, suggestion, TroupeRpcError } from "@troupe/client";
import type { AuthSession, DaemonClient, FleetRow, PinnedPlaneKey, PlaneVersionWord } from "@troupe/client";
import { shell } from "./shell";
import type { UpdateOffer, UpdatePlane, UpdateTarget } from "./shell";

/** How often the questions are asked again, and how often a wait looks again. */
export const updateTiming = { everyMs: 24 * 60 * 60 * 1000, waitMs: 1_000 };

export type UpdatePhase =
  | { kind: "idle" }
  | { kind: "offer"; offer: UpdateOffer }
  | { kind: "downloading"; offer: UpdateOffer; received: number; total: number | null }
  | { kind: "ready"; offer: UpdateOffer }
  | { kind: "waiting"; offer: UpdateOffer; why: string }
  | { kind: "installing"; offer: UpdateOffer }
  | { kind: "refused"; sentence: string };

/** The plane signing with a key other than the one pinned here: both fingerprints, and the person's yes. */
export interface PlaneKeyChange {
  pinned: string;
  offered: string;
  accept: () => void;
  /** Why accepting failed, where it did. */
  error: string | null;
}

export interface Updates {
  /** The plane's refusal of this version, as a sentence: the app keeps to this computer. */
  required: string | null;
  /** The plane's own version, as its `initialize` gave it; null while not asked or not said. */
  planeVersion?: string | null;
  /** The plane's key changed since this computer pinned it, for the person to accept. */
  planeKey: PlaneKeyChange | null;
  /** A policy the pinned key did not sign, said in a line: the update then does without it. */
  signatureLine: string | null;
  /** A newer version the plane recommends, as a quiet offer. */
  suggest: string | null;
  /** A newer release than the recommended one that supports the plane, offered more quietly. */
  newest: string | null;
  phase: UpdatePhase;
  /** Whether this host can update the app at all: a browser build cannot. */
  canUpdate: boolean;
  /** Download what was found, finding it first where nothing was. */
  update: () => void;
  /** Find the newest release that supports the plane, and download it. */
  updateNewest: () => void;
  /** The person said restart: wait for the turns here, stop the daemon, install. */
  restart: () => void;
  /** Put the question away until the next check. */
  later: () => void;
  dismissed: boolean;
}

/** A session on this computer with a turn at work, which a restart waits for. */
function atWork(rows: FleetRow[]): FleetRow | undefined {
  return rows.find((r) => onThisComputer(r.kind) && r.status !== null && ["thinking", "acting", "compacting"].includes(r.status));
}

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

const samePlane = (a: string, b: string) => a.replace(/\/+$/, "") === b.replace(/\/+$/, "");

/**
 * The key this computer pinned for the plane signed in to, which the daemon keeps; null
 * with no daemon, one from before the key, or none pinned for this plane.
 */
async function pinnedFor(daemon: DaemonClient | null, planeUrl: string): Promise<PinnedPlaneKey | null> {
  if (!daemon) return null;
  try {
    const key = (await daemon.identity()).plane_key;
    return key && samePlane(key.plane_url, planeUrl) ? key : null;
  } catch {
    return null;
  }
}

/**
 * `rows` reads the list as it is now, which a restart waits on: a function, because the
 * list is built after this, from what the plane said here. Null while this computer's
 * sessions are not known yet.
 */
export function useUpdates(auth: AuthSession | null, daemon: DaemonClient | null, rows: () => FleetRow[] | null): Updates {
  const updater = shell()?.updater ?? null;
  const [word, setWord] = useState<PlaneVersionWord | null>(null);
  const [held, setHeld] = useState<PinnedPlaneKey | null>(null);
  const [keyError, setKeyError] = useState<string | null>(null);
  // Whether the plane signed in to has answered, or could not be asked: the release check
  // waits for it, so that it asks for the version the plane recommends and never offers
  // one the plane would not serve. A sign-in is a new plane to hear from.
  const [heardFor, setHeardFor] = useState<AuthSession | null>(null);
  const heard = !auth || heardFor === auth;
  const [phase, setPhase] = useState<UpdatePhase>({ kind: "idle" });
  const [newest, setNewest] = useState<string | null>(null);
  const [round, setRound] = useState(0);
  const [dismissed, setDismissed] = useState(false);
  const phaseRef = useRef(phase);
  phaseRef.current = phase;
  const rowsRef = useRef(rows);
  rowsRef.current = rows;
  const daemonRef = useRef(daemon);
  daemonRef.current = daemon;

  // Once a day, both questions again.
  useEffect(() => {
    const timer = setInterval(() => setRound((n) => n + 1), updateTiming.everyMs);
    return () => clearInterval(timer);
  }, []);

  // And whenever the daemon says the plane's version policy changed.
  useEffect(() => {
    if (!daemon || !auth) return;
    return daemon.onConfigChanged((changed) => {
      if (changed.scope === "versions") setRound((n) => n + 1);
    });
  }, [daemon, auth]);

  // The plane's word on this version, for as long as somebody is signed in.
  useEffect(() => {
    if (!auth) {
      setWord(null);
      return;
    }
    let live = true;
    void (async () => {
      const key = await pinnedFor(daemon, auth.planeUrl);
      if (live) setHeld(key);
      await askPlane(auth, __TROUPE_VERSION__, key, shell()?.platform)
        .then((w) => {
          if (w.state !== "unknown" && w.signature?.state === "unsigned") console.info(w.signature.line);
          if (live) setWord(w);
        })
        .catch(() => live && setWord(null));
      if (live) setHeardFor(auth);
    })();
    return () => {
      live = false;
    };
  }, [auth, daemon, round]);

  const acceptKey = useCallback(() => {
    if (!daemon || !held?.offered) return;
    setKeyError(null);
    daemon.acceptPlaneKey({ fingerprint: held.offered.fingerprint, plane_url: held.plane_url }).then(
      () => setRound((n) => n + 1),
      (e: unknown) => setKeyError(errorText(e)),
    );
  }, [daemon, held]);

  const params = useCallback((): { version: string | null; plane: UpdatePlane | null } => {
    const versions = word && word.state !== "unknown" ? word.versions : null;
    if (!auth || !versions) return { version: null, plane: null };
    const signed = word && word.state !== "unknown" ? (word.signed ?? null) : null;
    return { version: versions["desktop"]?.recommended ?? null, plane: { url: auth.planeUrl, versions, signed } };
  }, [auth, word]);

  /** Ask the shell for a release; the offer, or null where there is nothing to move to. */
  const check = useCallback(async (target: UpdateTarget = "recommended"): Promise<UpdateOffer | null> => {
    if (!updater) return null;
    try {
      // Only a target other than the default is named, so a shell from before it reads the same.
      const found = await updater.check(target === "latest" ? { ...params(), target } : params());
      if (target === "recommended") setNewest(found.newest ?? null);
      if (found.state === "offer") {
        const { state: _state, ...offer } = found;
        return offer;
      }
      return null;
    } catch (e) {
      setPhase({ kind: "refused", sentence: errorText(e) });
      throw e;
    }
  }, [updater, params]);

  // On start, once a day, and when the plane's word changes. Not while an update is under
  // way: a download, the question before a restart, or the wait for a turn.
  useEffect(() => {
    if (!updater || !heard) return;
    if (!["idle", "offer", "refused"].includes(phaseRef.current.kind)) return;
    let live = true;
    check()
      .then((offer) => {
        if (!live) return;
        setPhase(offer ? { kind: "offer", offer } : { kind: "idle" });
        setDismissed(false);
      })
      .catch(() => undefined);
    return () => {
      live = false;
    };
  }, [updater, heard, check, round]);

  // The recommended release, as offered, or found first; or the newest supported one, which
  // is always found again, so that what the shell holds to install is that one.
  const download = useCallback((target: UpdateTarget) => {
    void (async () => {
      const now = phaseRef.current;
      if (!updater || !["idle", "offer", "refused"].includes(now.kind)) return;
      setDismissed(false);
      const offer = now.kind === "offer" && target === "recommended" ? now.offer : await check(target).catch(() => null);
      if (!offer) {
        if (phaseRef.current.kind !== "refused") setPhase({ kind: "idle" });
        return;
      }
      setPhase({ kind: "downloading", offer, received: 0, total: null });
      try {
        await updater.download((received, total) => setPhase({ kind: "downloading", offer, received, total }));
        setPhase({ kind: "ready", offer });
      } catch (e) {
        setPhase({ kind: "refused", sentence: errorText(e) });
      }
    })();
  }, [updater, check]);
  const update = useCallback(() => download("recommended"), [download]);
  const updateNewest = useCallback(() => download("latest"), [download]);

  const restart = useCallback(() => {
    void (async () => {
      const now = phaseRef.current;
      if (!updater || now.kind !== "ready") return;
      const offer = now.offer;
      // Never under a turn on this computer, nor before its sessions are known: on a busy
      // machine the offer is on screen before the daemon has answered.
      for (;;) {
        const rows = rowsRef.current();
        const busy = rows && atWork(rows);
        if (rows && !busy) break;
        const why = busy ? `Restarts when the turn in ${busy.title ?? busy.id} ends.` : "Restarts once this computer's sessions are known.";
        setPhase({ kind: "waiting", offer, why });
        await sleep(updateTiming.waitMs);
      }
      // The daemon's release is replaced only once it has stopped, and it stops only
      // between turns: asked again while it names one (Decision 865).
      let daemonStopped = false;
      const client = daemonRef.current;
      if (offer.daemon && client) {
        for (;;) {
          const answer = await client.stopBetweenTurns().catch((e: unknown) => e);
          if (answer instanceof TroupeRpcError || answer instanceof Error) break; // gone already, or too old to ask
          const said = answer as { stopping: boolean; reason?: string; at_work?: Array<{ id: string; workspace: string | null }> };
          if (said.stopping) {
            daemonStopped = true;
            break;
          }
          if (said.reason !== "at_work") break; // a terminal's own daemon: left running
          const where = said.at_work?.[0];
          setPhase({ kind: "waiting", offer, why: `Restarts when the turn in ${where?.workspace ?? where?.id ?? "a session"} ends.` });
          await sleep(updateTiming.waitMs * 2);
        }
      }
      setPhase({ kind: "installing", offer });
      try {
        await updater.install(daemonStopped);
      } catch (e) {
        setPhase({ kind: "refused", sentence: errorText(e) });
      }
    })();
  }, [updater]);

  const required = word?.state === "required" ? word.sentence : null;
  const suggest = word?.state === "served" ? suggestion(word.clientUpdate, __TROUPE_VERSION__) : null;
  const signature = word && word.state !== "unknown" ? word.signature : undefined;
  // A plane that signs nothing is taken as it always was: said in the log, not on screen,
  // where an older plane would have the app say so every day.
  const signatureLine = signature?.state === "refused" ? signature.sentence : null;
  const planeKey: PlaneKeyChange | null =
    held?.offered && auth ? { pinned: held.fingerprint, offered: held.offered.fingerprint, accept: acceptKey, error: keyError } : null;

  return {
    required,
    planeVersion: word?.state === "served" ? (word.planeVersion ?? null) : null,
    planeKey,
    signatureLine,
    suggest,
    newest,
    phase,
    canUpdate: Boolean(updater),
    update,
    updateNewest,
    restart,
    later: useCallback(() => setDismissed(true), []),
    dismissed,
  };
}
