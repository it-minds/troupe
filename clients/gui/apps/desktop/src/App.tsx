// The shell. Sign in, or use this computer only, then the launcher — or the one list, for
// a person who chose to start there — and the things you reach from them.
//
// There is no router and no session state: which screen is showing is a local
// variable, and every screen rebuilds itself from the platform and the machine running
// the work. Closing the window loses a scroll position.
//
// Which of the two the app is talking to is its mode (`mode.ts`), and the screens are
// handed what the mode gives them rather than guessing from whether somebody happens to
// be signed in: in local mode there is no `auth`, the screens that only a plane can fill
// are not offered, and nothing here calls a plane.

import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import type { JSX } from "react";
import { PlaneOwn, appLink, awaitingYou, onThisComputer, planeAddress } from "@troupe/client";
import type { AuthSession, FleetRow, OwnPlane, SessionKind } from "@troupe/client";
import { useAdmin, useArchived, useDaemon, useFeedback, useFleet, useLifespans, useMarks, useOwnTriggerSource } from "./hooks";
import { useUpdates } from "./updates";
import { DraftContext } from "./draft";
import { UpdateBanner } from "./views/Update";
import { Agents } from "./views/Agents";
import { chooseLocalOnly, storedLocalOnly } from "./mode";
import type { AppMode } from "./mode";
import { useNotifications, usePlaneNotifications } from "./notify";
import { useWaitingBadge } from "./badge";
import { useBackground } from "./background";
import { capabilities, likelyPlaneUrl, prefs, shell } from "./shell";
import { SESSION_GONE, addressOf, holdAddressPlace, placeOfAddress, sessionNotOpen, signInSentence, stepFor, stepForAddress, takeAddressPlace, writeAddress } from "./links";
import { AppBanner, usePlaneOffers } from "./views/AppBanner";
import type { LinkPlace } from "./links";
import { useSharedPrefs } from "./shared";
import { firstRunLook, hasChosen, markChosen, useAppearance } from "./theme";
import { Approvals } from "./views/Approvals";
import { Artifacts } from "./views/Artifacts";
import { MemoryScreen } from "./views/OwnMemory";
import { Launcher, opensOnLauncher } from "./views/Launcher";
import { Connect, Local } from "./views/Local";
import { ConnectScreen } from "./views/ConnectScreen";
import { Connections, useConnectionSource } from "./views/Connections";
import { LocalSchedules } from "./views/LocalSchedules";
import { AppearanceSettings, Onboarding } from "./views/Appearance";
import { NotificationSettings } from "./views/Notifications";
import { Notices } from "./views/Notices";
import { FirstRun, SetupScreen, setupProgress, useSetupNeeded } from "./views/Onboarding";
import { hasLocalSide, localSide, onAbsentSide, PlaneAway, planeSide, RailBody } from "./views/Rail";
import { LocalConnection, PlaneConnection } from "./views/Connection";
import type { ConnectionSide } from "./views/Connection";
import type { SetupOutcome } from "./views/Onboarding";
import { Review } from "./views/Review";
import { OwnTriggers } from "./views/OwnTriggers";
import { Sessions } from "./views/Sessions";
import { Session } from "./views/Session";
import { Opened } from "./views/Invites";
import { SendFeedback } from "./views/SendFeedback";
import { ProfilePage, Profiles } from "./views/Profiles";
import { newSession, SignIn } from "./views/SignIn";
import { StartSession } from "./views/StartSession";
import type { Opening } from "./views/attach";
import { Eye, Mask, Wordmark } from "./views/brand";
import { useNarrow } from "./narrow";
import { NavSheet } from "./sheet";

type Where =
  | { screen: "launcher" }
  | { screen: "sessions" }
  | { screen: "new"; profile?: string }
  | { screen: "approvals" }
  | { screen: "artifacts"; artifact?: string }
  | { screen: "memory" }
  | { screen: "review" }
  | { screen: "profiles"; profile?: string }
  | { screen: "connections" }
  | { screen: "triggers" }
  | { screen: "local" }
  | { screen: "connect"; workspace?: string }
  | { screen: "agents"; workspace?: string; agent?: string }
  | { screen: "schedules" }
  | { screen: "appearance" }
  | { screen: "notifications" }
  | { screen: "setup" }
  | { screen: "session"; id: string; kind?: SessionKind; workspace?: string; opening?: Opening };

/** How often an app working offline asks whether the plane is back. */
const OFFLINE_RETRY_MS = 15_000;

/**
 * A sign-in or a renewal the credential store would not keep, said in the window: the
 * session goes on, and the next launch asks for a sign-in again, which nobody would
 * otherwise know until it did. Read again at every token the session takes, so a later
 * renewal that was kept takes it away.
 */
function NotKept({ auth }: { auth: AuthSession | null }): JSX.Element | null {
  const [sentence, setSentence] = useState<string | null>(auth?.notKept ?? null);
  useEffect(() => {
    setSentence(auth?.notKept ?? null);
    if (!auth) return;
    return auth.onCredential(() => setSentence(auth.notKept));
  }, [auth]);
  if (!sentence) return null;
  return (
    <div className="banner offline" role="status">
      <p>{sentence}</p>
    </div>
  );
}

/**
 * This computer's daemon became ready after the screen on show was entered: it linked to
 * the person, or its socket opened again. A screen asks the daemon once at its start and
 * again when the client arrives, so a client that comes late is no loss; but one that was
 * there and not yet linked refused the first ask as not signed in, and one that opened
 * again may be a daemon that restarted and holds other sessions and no token. The screen
 * cannot tell. Where the person has typed nothing on it the app remounts it by itself,
 * since that loses nothing; where they have, it does not, since that would lose what they
 * are in the middle of, and says so and offers the refresh, which is a remount of that one
 * screen; the banner goes at the refresh and at the next screen.
 */
function DaemonReady({ onRefresh }: { onRefresh: () => void }): JSX.Element {
  return (
    <div className="banner ready" role="status">
      <p>This computer's daemon is ready now; this screen opened before it was.</p>
      <button className="link" onClick={onRefresh}>
        Refresh
      </button>
    </div>
  );
}

/**
 * Whether the person changed the screen and it still holds it: a text field with text in
 * it, any other control they changed, or a fill or choice a button made and said so
 * (`marked`). A field the screen has since dropped holds nothing.
 */
function hasDraft({ fields, marked }: { fields: Set<Element>; marked: boolean }): boolean {
  if (marked) return true;
  for (const el of fields) {
    if (!el.isConnected) continue;
    if (el instanceof HTMLTextAreaElement) {
      if (el.value.trim() !== "") return true;
    } else if (el instanceof HTMLInputElement && !["checkbox", "radio", "range", "color", "file"].includes(el.type)) {
      if (el.value.trim() !== "") return true;
    } else return true;
  }
  return false;
}

/**
 * Which screen `where` is, so a move can be told from a re-render: the rail's entry for
 * the screen already on show, pressed again, is not a new screen.
 */
function placeOf(where: Where): string {
  switch (where.screen) {
    case "session":
      return `session ${where.id}`;
    case "agents":
      return `agents ${where.workspace ?? ""} ${where.agent ?? ""}`;
    case "profiles":
      return `profiles ${where.profile ?? ""}`;
    case "artifacts":
      return `artifacts ${where.artifact ?? ""}`;
    default:
      return where.screen;
  }
}

/** The workspace a session on this computer works in, for the agents manager it opens. */
function workspaceOf(row: { kind: SessionKind; raw: unknown } | undefined): { workspace?: string } {
  const workspace = row && onThisComputer(row.kind) ? (row.raw as { workspace?: unknown } | null)?.workspace : undefined;
  return typeof workspace === "string" && workspace ? { workspace } : {};
}

/** What the phone's top bar calls the screen on show: the rail's word for where it is. */
function screenTitle(where: Where): string {
  switch (where.screen) {
    case "launcher":
    case "sessions":
    case "session":
      return "Sessions";
    case "new":
      return "New session";
    case "approvals":
      return "Waiting for you";
    case "artifacts":
      return "Artifacts";
    case "memory":
      return "Memory";
    case "review":
      return "Review";
    case "profiles":
      return "Profiles";
    case "connections":
      return "Connections";
    case "triggers":
      return "Your triggers";
    case "local":
      return "This computer";
    case "agents":
      return "Agents";
    case "schedules":
      return "Schedules";
    case "connect":
      return "Tools and skills";
    case "appearance":
      return "Appearance";
    case "notifications":
      return "Notifications";
    case "setup":
      return "Setup";
  }
}

/** Where a start lands: the launcher, or the list for a person who chose it. */
function startScreen(): Where {
  return opensOnLauncher() ? { screen: "launcher" } : { screen: "sessions" };
}

export function App(): JSX.Element {
  const [localOnly, setLocalOnlyState] = useState(storedLocalOnly);
  // Plane mode with the plane not answering, and the person carrying on here meanwhile.
  // Not remembered: the next launch asks the plane first, which is the point of it.
  const [offline, setOffline] = useState(false);
  // Offline, and the plane has answered again but no longer honours the stored sign-in.
  const [expired, setExpired] = useState(false);
  const [asking, setAsking] = useState(0);
  const [checking, setChecking] = useState(false);
  const [auth, setAuth] = useState<AuthSession | null>(null);
  // A first run that has just named a plane: the sign-in screen signs in to it at once
  // rather than ask for it again. Spent by the sign-in, or by leaving plane mode.
  const [signInNow, setSignInNow] = useState(false);
  const signedIn = useCallback((a: AuthSession) => {
    setSignInNow(false);
    setAuth(a);
  }, []);
  // The launcher, unless the person has said the list (Decision 709). A first run ends
  // where it ends — on the session it started, or on the list — and the next start is
  // the first that opens here.
  const [where, setWhere] = useState<Where>(startScreen);
  // Given the sign-in, so the daemon is handed the plane token it seals with (#365).
  const daemon = useDaemon(auth);
  // How ready the daemon was when the screen on show was entered, and how many times
  // the person has asked for that screen again since. A move resets the former; a
  // refresh bumps the latter, which remounts the screen.
  const place = placeOf(where);
  const readiness = { opened: daemon.opened, linked: Boolean(daemon.identity?.linked) };
  const [entered, setEntered] = useState({ place, ...readiness, remount: 0 });
  if (entered.place !== place) setEntered({ place, ...readiness, remount: entered.remount });
  const readySince = daemon.opened > entered.opened || (readiness.linked && !entered.linked);
  const refreshScreen = (): void => setEntered({ place, ...readiness, remount: entered.remount + 1 });
  // What the person has typed into on the screen on show since it was entered or
  // refreshed: the fields an input or a change came from, and whether a button said it
  // filled or chose something, kept for that screen alone.
  const screenKey = `${place}#${entered.remount}`;
  const typed = useRef<{ key: string; fields: Set<Element>; marked: boolean }>({ key: screenKey, fields: new Set(), marked: false });
  if (typed.current.key !== screenKey) typed.current = { key: screenKey, fields: new Set(), marked: false };
  // What a button that fills or chooses calls: it fires neither an input nor a change.
  const markDraft = useCallback(() => {
    typed.current.marked = true;
  }, []);
  // Heard on the screens' container, whenever it is drawn: the sign-in and setup screens
  // come before it.
  const main = useCallback((el: HTMLElement | null) => {
    if (!el) return;
    const heard = (e: Event): void => {
      if (e.target instanceof Element) typed.current.fields.add(e.target);
    };
    el.addEventListener("input", heard, true);
    el.addEventListener("change", heard, true);
    return () => {
      el.removeEventListener("input", heard, true);
      el.removeEventListener("change", heard, true);
    };
  }, []);
  // The theme, light or dark and notifications follow the person through the daemon (troupe #57).
  useSharedPrefs(daemon.client);
  // What the plane makes of this version, and the app's own update (Decision 874). A
  // plane that does not serve this version is not used: the app keeps to this computer,
  // as it does offline, and says what to install instead.
  const rowsNow = useRef<FleetRow[] | null>(null);
  const updates = useUpdates(auth, daemon.client, () => rowsNow.current);
  const refused = updates.required !== null;
  const planeAuth = refused ? null : auth;
  const mode: AppMode = localOnly || offline || refused ? "local" : "plane";
  const { snapshot, store, refresh } = useFleet(planeAuth, daemon.client);
  const archived = useArchived(store, planeAuth, daemon.client);
  const marks = useMarks(store, planeAuth, daemon.client);
  const lifespans = useLifespans(planeAuth, daemon.client);
  const feedback = useFeedback(planeAuth);
  const [sendingFeedback, setSendingFeedback] = useState(false);
  const { source: ownTriggers, known: knowsOwnTriggers } = useOwnTriggerSource(planeAuth);
  const { source: connections, known: knowsConnectionsOfMine } = useConnectionSource(planeAuth);
  // Not known while the daemon is still being found, or has not answered its first list.
  const daemonUnheard = daemon.status === "searching" || (daemon.client !== null && !snapshot.sources["daemon"]);
  rowsNow.current = daemonUnheard ? null : snapshot.rows;
  // Only the Review screen still needs it: `admin.runs.list` is how a reviewer finds
  // the runs nobody has looked at. Administration itself is the console's, at /admin.
  const adminApi = useAdmin(planeAuth);
  // What the person's own memory and artifacts are read and changed through: the plane the
  // app is signed in to, by the sign-in's own gated `rpc`, as the console reads them; this
  // computer's daemon, as the person it is signed in as, only where the app is not signed
  // in; and nothing under Local only.
  const ownPlane = useMemo(() => (planeAuth ? new PlaneOwn((method, params) => planeAuth.rpc(method, params), planeAuth.planeUrl) : null), [planeAuth]);
  const own: OwnPlane | null = localOnly ? null : (ownPlane ?? daemon.client);
  // The daemon became ready after the screen on show was entered. Not said on the
  // new-session screen, whose "On this computer" turns on by itself; nor on the session
  // list, whose rows are the fleet's, held here and read live, so a remount would ask
  // nothing again and only close a row's open ⋯ under the person's hand; and Memory and
  // Artifacts read the plane when signed in, so a daemon getting ready changes nothing they
  // show. Elsewhere the screen is remounted by itself when the person has typed nothing on
  // it, since then a remount loses nothing; with a draft, and on a session, whose remount
  // reads its transcript again from the top and loses the place in it, the banner offers
  // the refresh instead.
  const readySinceSaid = readySince && where.screen !== "new" && where.screen !== "sessions" && !(ownPlane && !localOnly && (where.screen === "memory" || where.screen === "artifacts"));
  const remountsItself = readySinceSaid && where.screen !== "session";
  useEffect(() => {
    if (remountsItself && !hasDraft(typed.current)) refreshScreen();
    // Asked once as the daemon turns ready for this screen, not at every render after.
  }, [remountsItself, screenKey]);
  const readySinceShown = readySinceSaid && (!remountsItself || hasDraft(typed.current));
  const appearance = useAppearance();
  // On a phone the rail is a top bar, and its destinations a sheet opened from it.
  const narrow = useNarrow();
  const [menu, setMenu] = useState(false);
  // The connection whose details are open, from its row at the rail's foot.
  const [connection, setConnection] = useState<ConnectionSide | null>(null);
  const closeConnection = useCallback(() => setConnection(null), []);
  const closeMenu = useCallback(() => setMenu(false), []);
  // Opening a session reads it, which clears its row's `unseen` at the daemon: the row
  // says so now rather than at the next poll. What rows count while nobody reads their
  // session is what a notification says (notify.ts).
  const onScreen = where.screen === "session" ? where.id : null;
  useEffect(() => {
    if (onScreen) store.patch(onScreen, { unseen: null });
  }, [onScreen, store]);
  // A notification the person answered leads to its session (notify.ts).
  const openSession = useCallback((id: string) => setWhere({ screen: "session", id }), []);
  useNotifications(snapshot.rows, onScreen, openSession);
  usePlaneNotifications(planeAuth);
  // The installed app's icon counts the sessions waiting for the person; signed out, none.
  const waiting = awaitingYou(snapshot.rows).length;
  useWaitingBadge(mode === "plane" && !auth ? 0 : waiting);
  // Closing the window keeps the app running in the tray, as this computer's setting says.
  useBackground();
  // Asked once, on this person's first sign-in, and never again. Tracked per subject:
  // two people on one computer are two first sign-ins, and the second should not
  // inherit an answer the first one gave.
  const [chosen, setChosen] = useState(false);
  // This window's first run picked the look a moment ago, and the person who finishes it
  // is the one who signs in next: their first sign-in takes that pick as their answer.
  // Kept for this window across the browser build's sign-in, which reloads the page.
  const [lookPicked, setLookPickedState] = useState(firstRunLook.picked);
  const setLookPicked = useCallback((on: boolean) => {
    firstRunLook.set(on);
    setLookPickedState(on);
  }, []);
  const firstSignIn = auth !== null && !chosen && !hasChosen(auth.me?.subject);
  useEffect(() => {
    // Spent by the first sign-in after the run, whoever had answered before.
    if (!lookPicked || !auth) return;
    if (firstSignIn) {
      markChosen(auth.me?.subject);
      setChosen(true);
    }
    setLookPicked(false);
  }, [firstSignIn, lookPicked, auth, setLookPicked]);
  const planeUrl = prefs.get("planeUrl", likelyPlaneUrl());
  const offers = usePlaneOffers(planeAuth);

  // The app's own `troupe://` links (links.ts). A link to a plane the app is not signed in
  // to waits here while the sign-in screen asks, filled in with its address; signed in to
  // another, the window asks before signing out of it; signed in there, it goes straight to
  // the place. Anything else is one line, and nothing happens.
  //
  // The browser build's own address names a place the same way (links.ts): read before the
  // first draw, so the sign-in screen is already the one that asks, and again when it changes
  // in an open tab. A place that waits for a sign-in is held for this tab, since a browser's
  // sign-in leaves the page and comes back to the app's bare address.
  const [arrived] = useState(() => {
    const place = takeAddressPlace();
    const step = place ? stepForAddress(place, prefs.get("planeUrl", likelyPlaneUrl()) || null, { signedIn: null, localOnly }) : null;
    return step;
  });
  const [linked, setLinked] = useState<{ plane: string; sentence: string; then: LinkPlace; switching: boolean } | null>(() =>
    arrived?.do === "sign-in" ? { plane: arrived.plane, sentence: arrived.sentence, then: arrived.then, switching: false } : null,
  );
  // An address's place waiting for whichever plane the person signs in to.
  const [waitingPlace, setWaitingPlace] = useState<LinkPlace>(() => (arrived?.do === "wait" ? arrived.then : null));
  const [linkNote, setLinkNote] = useState<string | null>(() => (arrived?.do === "say" ? arrived.sentence : null));
  const linkContext = useRef({ signedIn: null as string | null, localOnly });
  linkContext.current = { signedIn: planeAuth?.planeUrl ?? null, localOnly };
  // A session is asked for once at the click, so a place that is gone or not shared says so
  // in the line rather than opening on nothing.
  const listedRef = useRef<(id: string) => boolean>(() => false);
  listedRef.current = (id) => snapshot.rows.some((r) => r.id === id) || archived.rows.some((r) => r.id === id);
  const authRef = useRef<AuthSession | null>(null);
  authRef.current = planeAuth;
  const goTo = useCallback((to: Exclude<LinkPlace, null>) => {
    if (to.screen === "artifacts") return setWhere({ screen: "artifacts", artifact: to.artifact });
    void sessionNotOpen(to.id, listedRef.current(to.id), authRef.current, SESSION_GONE).then((sentence) => {
      if (sentence === null) setWhere({ screen: "session", id: to.id });
      else setLinkNote(sentence);
    });
  }, []);
  const follow = useCallback(
    (step: ReturnType<typeof stepForAddress>) => {
      if (step.do === "say") setLinkNote(step.sentence);
      else if (step.do === "go") {
        setLinked(null);
        goTo(step.to);
      } else if (step.do === "wait") setWaitingPlace(step.then);
      else if (step.do === "sign-in" || step.do === "switch") {
        setLinkNote(null);
        setLinked({ plane: step.plane, sentence: step.sentence, then: step.then, switching: step.do === "switch" });
        // Offline, the sign-in screen is behind the plane that does not answer; a link to a
        // plane is a reason to show it again.
        if (step.do === "sign-in") {
          setOffline(false);
          setExpired(false);
        }
      }
    },
    [goTo],
  );
  useEffect(() => {
    const hear = shell()?.onLinks;
    if (!hear) return;
    return hear((links) => {
      for (const text of links) follow(stepFor(text, linkContext.current));
    });
  }, [follow]);
  useEffect(() => {
    const changed = (): void => {
      const place = placeOfAddress(globalThis.location.hash);
      if (!place) return;
      const signedIn = linkContext.current.signedIn;
      follow(stepForAddress(place, signedIn ?? (prefs.get("planeUrl", likelyPlaneUrl()) || null), linkContext.current));
    };
    globalThis.addEventListener("hashchange", changed);
    return () => globalThis.removeEventListener("hashchange", changed);
  }, [follow]);
  // Held across a sign-in that leaves the page, and let go of once it is reached or refused.
  const heldPlace = linked && !linked.switching ? linked.then : waitingPlace;
  useEffect(() => holdAddressPlace(heldPlace), [addressOf(heldPlace)]);
  // Signed in to the link's plane at last, or to any plane for an address that named none:
  // on to the place it named.
  useEffect(() => {
    if (!planeAuth) return;
    if (waitingPlace) {
      setWaitingPlace(null);
      goTo(waitingPlace);
    }
    if (!linked || linked.switching) return;
    if ((planeAddress(planeAuth.planeUrl) ?? planeAuth.planeUrl) !== linked.plane) return;
    const then = linked.then;
    setLinked(null);
    if (then) goTo(then);
  }, [linked, waitingPlace, planeAuth, goTo]);
  // The address bar says where the person is, signed in to a plane, so copying it is a web
  // link to the same place; nothing is written while an address's place still waits. An
  // address that was not opened is said in the line and gives way to where the person still is.
  const shownPlace: LinkPlace = where.screen === "session" ? { screen: "session", id: where.id } : where.screen === "artifacts" && where.artifact ? { screen: "artifacts", artifact: where.artifact } : null;
  useEffect(() => {
    if (heldPlace) return;
    writeAddress(planeAuth ? addressOf(shownPlace) : "");
  }, [addressOf(shownPlace), addressOf(heldPlace), planeAuth, linkNote]);
  useEffect(() => {
    if (!linkNote) return;
    const t = setTimeout(() => setLinkNote(null), 8000);
    return () => clearTimeout(t);
  }, [linkNote]);
  // A fresh machine in local mode meets the first run's questions; the daemon says whether
  // they are needed, once per connection and again as the person leaves Setup, and in
  // either mode how far they have got, which the rail's card counts.
  const setup = useSetupNeeded(daemon.client, where.screen === "setup" ? 1 : 0);
  // Which sides this install has: a plane unless Local only is on (an install with none
  // configured is at the sign-in, not here), and this computer where a daemon can be found
  // or this window has been told of one. A daemon let go of on This computer stays a side
  // until the next load, so the page that says how to connect it again does not vanish
  // under the person. A screen of a side the install does not have gives way to Sessions.
  const hadLocal = useRef(false);
  if (hasLocalSide(daemon) || capabilities().localSessions) hadLocal.current = true;
  const sides = { local: hadLocal.current, plane: !localOnly };
  useEffect(() => {
    if (onAbsentSide(where.screen, sides)) setWhere({ screen: "sessions" });
  }, [where.screen, sides.local, sides.plane]);

  const signOut = useCallback(async () => {
    // The daemon gives back the plane token this app handed it, where it is this person's
    // at this plane, and seals nothing until somebody signs in again (#381).
    if (auth?.me) void daemon.client?.signOutIdentity({ plane_url: auth.planeUrl, subject: auth.me.subject }).catch(() => undefined);
    await auth?.signOut();
    setAuth(null);
    // Signing back in is a start like any other, so it lands where a start does.
    setWhere(startScreen());
    // Whoever signs in next is a different person until proved otherwise, and whether
    // *they* have picked a theme is a question about them.
    setChosen(false);
    setLookPicked(false);
  }, [auth, daemon.client, setLookPicked]);

  const setLocalOnly = useCallback((on: boolean) => {
    chooseLocalOnly(on);
    setLocalOnlyState(on);
    setOffline(false);
    setExpired(false);
    setSignInNow(false);
    // Let go of, not signed out of: the refresh token stays in its store, so turning
    // this off again signs straight back in. Signing out is a different button.
    if (on) setAuth(null);
    // The daemon keeps the promise for the sessions this app runs: it is told now, and a
    // socket dialled later says it at its `initialize`.
    void daemon.client?.setLocalOnly(on).catch(() => undefined);
  }, [daemon.client]);

  // Offline, the plane is asked again every so often, and the app goes back to it the
  // moment it answers — with the sessions that ran here still in the one list, because
  // they were never the plane's to take away. "Try now" asks at once.
  useEffect(() => {
    if (!offline || expired || !planeUrl) return;
    let live = true;
    const ask = (): void => {
      const session = newSession(planeUrl);
      setChecking(true);
      // Discovery first, because it is the question "is it there?": a stored sign-in
      // that is missing answers `null` without asking anybody, which is not the plane
      // coming back.
      session
        .discover()
        .then(() => session.restore())
        .then((signedIn) => {
          if (!live) return;
          if (signedIn) {
            setAuth(session);
            setOffline(false);
          } else {
            setExpired(true);
          }
        })
        .catch(() => undefined) // still not answering
        .finally(() => live && setChecking(false));
    };
    if (asking > 0) ask();
    const timer = setInterval(ask, OFFLINE_RETRY_MS);
    return () => {
      live = false;
      clearInterval(timer);
    };
  }, [offline, expired, planeUrl, asking]);

  if (mode === "plane" && !auth) {
    return (
      <SignIn
        key={linked && !linked.switching ? linked.plane : ""}
        linkFor={linked && !linked.switching ? { plane: linked.plane, sentence: linked.sentence } : null}
        note={linkNote}
        signInNow={signInNow}
        onSignedIn={signedIn}
        onLocalOnly={() => setLocalOnly(true)}
        onOffline={() => {
          setSignInNow(false);
          setOffline(true);
        }}
      />
    );
  }

  // Where a run ends: on the session it started, on the list, or at the sign-in screen
  // for a plane — which is local-only turned off again, signing in to the plane's address
  // straight away when the run was given one. Signed in, it lands where a start does; and
  // so it does at once where the plane signed in to does not serve this version, which
  // the banner there says in words, since there is no sign-in to go to.
  const setupDone = (outcome: SetupOutcome): void => {
    setup.done();
    refresh();
    if (outcome.plane !== null) {
      setLocalOnly(false);
      setWhere(startScreen());
      if (outcome.plane) {
        prefs.set("planeUrl", outcome.plane);
        setSignInNow(true);
      }
    } else {
      // The first session is a start like one from the start screen: onboarding, then the
      // librarian on a missing brief.
      setWhere(
        outcome.sessionId
          ? { screen: "session", id: outcome.sessionId, kind: "local", ...(outcome.workspace ? { workspace: outcome.workspace } : {}) }
          : { screen: "sessions" },
      );
    }
  };

  if (mode === "local" && daemon.client && setup.needed === true) {
    return (
      <FirstRun
        client={daemon.client}
        opened={daemon.opened}
        appearance={appearance}
        onDone={(outcome) => {
          // The first run opened on the look, so the sign-in it ends on does not ask again.
          setLookPicked(true);
          setupDone(outcome);
        }}
      />
    );
  }

  // A private session another device holds, taken over by this computer's daemon, and the
  // list asked again so its row says how it stands now; with `restore`, the plane's copy
  // restored over this computer's first, where the two diverged (troupe #1052).
  const thisComputer = daemon.client;
  const claim = thisComputer
    ? (id: string, opts?: { restore?: boolean }) =>
        thisComputer.claimSession(id, opts ?? {}).then((claimed) => {
          refresh();
          return claimed.aside ?? null;
        })
    : undefined;

  if (auth && firstSignIn && !lookPicked) {
    return (
      <Onboarding
        name={auth.me?.display_name ?? null}
        appearance={appearance}
        onDone={() => {
          markChosen(auth.me?.subject);
          setChosen(true);
        }}
      />
    );
  }

  const planeError = snapshot.sources["plane"]?.error ?? null;
  // An archived session is in no list but the archived ones, and opens as any other does.
  const row =
    where.screen === "session" ? (snapshot.rows.find((r) => r.id === where.id) ?? archived.rows.find((r) => r.id === where.id)) : undefined;
  const caps = capabilities();
  const local = snapshot.rows.filter((r) => onThisComputer(r.kind)).length;

  // In a browser, the app offered at the place on show (views/AppBanner.tsx), at the plane
  // signed in to; before one is, `troupe://open` alone, which brings the app forward.
  const signedPlane = planeAuth?.planeUrl ?? null;
  const appHere = appLink(
    signedPlane && shownPlace
      ? shownPlace.screen === "session"
        ? { kind: "session", id: shownPlace.id, plane: signedPlane }
        : { kind: "artifact", id: shownPlace.artifact, plane: signedPlane }
      : { kind: "open", plane: signedPlane },
  );
  const appBanner = <AppBanner link={appHere} downloads={offers.downloads} />;

  // A link that was not followed, and one for another plane than the one signed in to.
  const linkBanners = (
    <>
      {linkNote && (
        <div className="banner offline" role="status">
          <p>{linkNote}</p>
          <button className="link" onClick={() => setLinkNote(null)}>
            Dismiss
          </button>
        </div>
      )}
      {linked?.switching && planeAuth && (
        <div className="banner ready" role="status">
          <p>{linked.sentence}</p>
          <button
            className="link"
            onClick={() => {
              const going = linked;
              void signOut().then(() => setLinked({ ...going, switching: false, sentence: signInSentence(going.plane) }));
            }}
          >
            Sign out and sign in there
          </button>
          <button className="link" onClick={() => setLinked(null)}>
            Stay here
          </button>
        </div>
      )}
    </>
  );

  // The front of house: no rail, three tiles, and the same rows the list shows. The app
  // opens on it and the lockup in the rail opens it again; every tile leads into the shell.
  if (where.screen === "launcher") {
    return (
      <>
      <Launcher
        rows={snapshot.rows}
        auth={planeAuth}
        daemon={daemon}
        planeUrl={planeUrl}
        offline={offline}
        localOnly={localOnly}
        notice={
          <>
            {appBanner}
            <UpdateBanner updates={updates} />
            <NotKept auth={planeAuth} />
            {linkBanners}
          </>
        }
        onNew={() => setWhere({ screen: "new" })}
        onSessions={() => setWhere({ screen: "sessions" })}
        onApprovals={() => setWhere({ screen: "approvals" })}
        onSettings={() => setWhere({ screen: "local" })}
        onOpen={(id) => setWhere({ screen: "session", id })}
      />
      <Notices auth={planeAuth} />
      </>
    );
  }

  // Each side's state, said once at the rail's foot and beside its group's heading.
  const localState = sides.local ? localSide(daemon) : null;
  const planeState = sides.plane ? planeSide({ signedIn: planeAuth !== null, listError: planeError, offline, expired, refused }) : null;
  const setupState = setup.needed === true && setup.flow ? setupProgress(setup.flow) : setup.needed === false ? ("finished" as const) : null;

  // The rail's destinations and who you are: down the rail's side on a wide window, and in
  // the sheet the top bar opens on a phone, where pressing one shuts the sheet.
  const destinations = (
    <RailBody
      current={where.screen}
      go={(screen) => setWhere({ screen })}
      local={localState}
      plane={planeState}
      sessions={snapshot.rows.length}
      waiting={waiting}
      here={local}
      setup={setupState}
      onLocalRow={() => setConnection("local")}
      onPlaneRow={() => setConnection("plane")}
      me={
        planeAuth ? (
          <div className="me">
            <div className="name">{planeAuth.me?.display_name ?? planeAuth.me?.subject ?? "Signed in"}</div>
            <div className="teams muted">{planeAuth.me?.teams.join(", ") || "no team"}</div>
            <div className="host muted micro" title={`Your sign-in is kept in: ${caps.secrets.replace("-", " ")}`}>
              {caps.shellName ?? "browser"}
            </div>
            {feedback && (
              <button className="link" title="Send feedback to your administrators" onClick={() => setSendingFeedback(true)}>
                Feedback…
              </button>
            )}
            <button className="link" onClick={() => void signOut()}>
              Sign out
            </button>
          </div>
        ) : (
          // Nobody is signed in, and nobody needs to be: the sessions here belong to
          // this computer's user, so that is who is named. How each side stands is the
          // connection rows' to say.
          <div className="me">
            <div className="name">This computer</div>
            {daemon.user?.name && <div className="teams muted">{daemon.user.name}</div>}
            <div className="host muted micro">{caps.shellName ?? "browser"}</div>
          </div>
        )
      }
    />
  );

  return (
    <div className={narrow ? "app narrow" : "app"}>
      {narrow ? (
        <header className="top-bar">
          <button type="button" className="top-mark" title="Home" onClick={() => setWhere({ screen: "launcher" })}>
            <Mask size={24} label="Troupe" />
          </button>
          <span className="top-title">{screenTitle(where)}</span>
          <button
            type="button"
            className="top-menu"
            aria-haspopup="dialog"
            aria-expanded={menu}
            aria-label={waiting > 0 ? `Menu, ${waiting} waiting for you` : "Menu"}
            onClick={() => setMenu(true)}
          >
            <span aria-hidden="true">☰</span>
            {waiting > 0 && (
              <span className="pill waiting" aria-hidden="true">
                <Eye status="waiting" />
                {waiting}
              </span>
            )}
          </button>
        </header>
      ) : (
        <div className="rail">
          <Wordmark size={24} onClick={() => setWhere({ screen: "launcher" })} />
          {destinations}
        </div>
      )}
      {narrow && menu && (
        <NavSheet onClose={closeMenu}>
          <div
            className="nav-sheet-body"
            onClick={(e) => {
              if (e.target instanceof Element && e.target.closest("button")) closeMenu();
            }}
          >
            {destinations}
          </div>
        </NavSheet>
      )}
      {sendingFeedback && planeAuth && <SendFeedback auth={planeAuth} onClose={() => setSendingFeedback(false)} />}
      {connection === "local" && localState && (
        <LocalConnection side={localState} daemon={daemon} onOpenLocal={() => setWhere({ screen: "local" })} onClose={closeConnection} />
      )}
      {connection === "plane" && planeState && (
        <PlaneConnection
          side={planeState}
          planeUrl={auth?.planeUrl ?? planeUrl}
          version={updates.planeVersion ?? null}
          me={auth?.me ?? null}
          listError={planeAuth ? planeError : null}
          // Offline, signing in is the sign-in screen, which asks the plane again and says how it answers.
          onSignIn={
            offline
              ? () => {
                  setOffline(false);
                  setExpired(false);
                }
              : null
          }
          onSignOut={auth ? () => void signOut() : null}
          onLocalOnly={() => setLocalOnly(true)}
          onClose={closeConnection}
        />
      )}

      <main ref={main}>
        {appBanner}
        <UpdateBanner updates={updates} />
        <NotKept auth={planeAuth} />
        {offline && (
          <div className="banner offline">
            <p>
              {expired
                ? "The platform is answering again. Sign in to see your team's sessions beside these; the ones here carry on either way."
                : "The platform is not answering, so this is the sessions on this computer. Troupe goes back to it by itself when it answers."}
            </p>
            <span className="micro">{planeUrl}</span>
            {expired ? (
              <button
                className="link"
                onClick={() => {
                  setOffline(false);
                  setExpired(false);
                }}
              >
                Sign in
              </button>
            ) : (
              <button className="link" disabled={checking} onClick={() => setAsking((n) => n + 1)}>
                {checking ? "Asking…" : "Try now"}
              </button>
            )}
          </div>
        )}

        {readySinceShown && <DaemonReady onRefresh={refreshScreen} />}

        {linkBanners}

        {/* Keyed so a refresh is a remount of the screen alone, never of the window. */}
        <DraftContext.Provider key={entered.remount} value={markDraft}>
          {where.screen === "sessions" && (
            <Sessions
              rows={snapshot.rows}
              loading={snapshot.loading}
              error={planeError}
              onOpen={(id) => setWhere({ screen: "session", id })}
              onStart={() => setWhere({ screen: "new" })}
              onClaim={claim}
              archived={archived}
              marks={marks}
              lifespans={lifespans}
            />
          )}

          {where.screen === "new" && (
            <StartSession
              key={where.profile ?? ""}
              profile={where.profile}
              auth={planeAuth}
              daemon={daemon.client}
              daemonStatus={daemon.status}
              linked={Boolean(daemon.identity?.linked)}
              rows={snapshot.rows}
              onClose={() => setWhere({ screen: "sessions" })}
              onProfile={(profile) => setWhere({ screen: "profiles", profile })}
              onCreated={(id, kind, workspace, opening) => {
                refresh();
                setWhere({ screen: "session", id, kind, ...(workspace ? { workspace } : {}), ...(opening ? { opening } : {}) });
              }}
            />
          )}

          {where.screen === "local" && (
            <Local
              daemon={daemon}
              auth={planeAuth}
              me={planeAuth?.me ? { subject: planeAuth.me.subject, display_name: planeAuth.me.display_name } : null}
              planeUrl={planeAuth?.planeUrl ?? ""}
              localOnly={localOnly}
              onLocalOnly={setLocalOnly}
              onConnect={() => setWhere({ screen: "connect" })}
            />
          )}

          {where.screen === "schedules" && <LocalSchedules client={daemon.client} onOpen={(id) => setWhere({ screen: "session", id, kind: "local" })} />}

          {where.screen === "connect" && <ConnectScreen key={where.workspace ?? ""} client={daemon.client} workspace={where.workspace} />}

          {where.screen === "agents" && (
            <Agents
              key={`${where.workspace ?? ""}:${where.agent ?? ""}`}
              client={daemon.client}
              rows={snapshot.rows}
              workspace={where.workspace}
              agent={where.agent}
              planeUrl={planeAuth?.planeUrl ?? null}
              onOpenSession={(id) => setWhere({ screen: "session", id })}
              onStarted={(id, kind, workspace) => {
                refresh();
                setWhere({ screen: "session", id, kind, ...(workspace ? { workspace } : {}) });
              }}
            />
          )}

          {where.screen === "review" && planeAuth && (
            <Review auth={planeAuth} admin={adminApi} daemon={daemon.client} teams={planeAuth.me?.teams ?? []} onOpen={(id) => setWhere({ screen: "session", id })} />
          )}

          {where.screen === "connections" && planeAuth && connections && <Connections source={connections} known={knowsConnectionsOfMine} />}

          {where.screen === "triggers" && planeAuth && ownTriggers && (
            <OwnTriggers source={ownTriggers} known={knowsOwnTriggers} onOpen={(id) => setWhere({ screen: "session", id })} />
          )}

          {/* The plane's pages still open while it is offline, and say so. */}
          {(where.screen === "review" || where.screen === "profiles" || where.screen === "connections" || where.screen === "triggers") && !planeAuth && planeState && (
            <PlaneAway what={where.screen === "review" ? "The runs to review" : where.screen === "triggers" ? "Your triggers" : where.screen === "connections" ? "Connections" : "Profiles"} side={planeState} />
          )}

          {where.screen === "profiles" &&
            planeAuth &&
            (where.profile ? (
              <ProfilePage
                key={where.profile}
                auth={planeAuth}
                name={where.profile}
                onBack={() => setWhere({ screen: "profiles" })}
                onStart={(profile) => setWhere({ screen: "new", profile })}
              />
            ) : (
              <Profiles auth={planeAuth} onOpen={(profile) => setWhere({ screen: "profiles", profile })} />
            ))}

          {where.screen === "artifacts" && (
            <Artifacts
              key={where.artifact ?? ""}
              open={where.artifact}
              via={own}
              daemon={daemon.client}
              daemonState={daemon}
              localOnly={localOnly}
              webApp={offers.app}
              onOpenSession={async (id) => {
                const listed = snapshot.rows.some((r) => r.id === id) || archived.rows.some((r) => r.id === id);
                const sentence = await sessionNotOpen(id, listed, planeAuth);
                if (sentence === null) setWhere({ screen: "session", id });
                return sentence;
              }}
            />
          )}

          {where.screen === "memory" && <MemoryScreen via={own} daemon={daemon.client} daemonState={daemon} localOnly={localOnly} teams={planeAuth?.me?.teams ?? []} />}

          {where.screen === "appearance" && <AppearanceSettings {...appearance} daemon={daemon.client} />}

          {where.screen === "notifications" && <NotificationSettings auth={planeAuth} local={sides.local} />}

          {where.screen === "setup" && (
            <SetupScreen client={daemon.client} opened={daemon.opened} onDone={setupDone} noDaemon={sides.local ? undefined : <Connect daemon={daemon} />} />
          )}

          {where.screen === "approvals" && (
            <Approvals
              auth={planeAuth}
              daemon={daemon.client}
              rows={snapshot.rows}
              onOpen={(id) => setWhere({ screen: "session", id })}
              onAnswered={refresh}
            />
          )}

          {where.screen === "session" && (
            <Opened row={row} sessionId={where.id} daemon={daemon.client} onBack={() => setWhere({ screen: "sessions" })}>
              <Session
                auth={planeAuth}
                daemon={daemon.client}
                machineUser={daemon.user?.subject ?? null}
                row={row}
                sessionId={where.id}
                created={where.kind}
                startedIn={where.workspace}
                onBack={() => setWhere({ screen: "sessions" })}
                marks={marks}
                onArchive={async (on) => {
                  if (!row) return;
                  await archived.set(row, on);
                  // Archived, it is no longer in the list the person came from, which is where they go.
                  if (on) setWhere({ screen: "sessions" });
                }}
                onGo={(screen) => setWhere({ screen })}
                sides={sides}
                onAgents={(agent) => setWhere({ screen: "agents", ...workspaceOf(row), ...(agent ? { agent } : {}) })}
                onProfile={planeAuth ? (profile) => setWhere({ screen: "profiles", profile }) : undefined}
                onStarted={(id, kind, workspace) => {
                  refresh();
                  setWhere({ screen: "session", id, kind, ...(workspace ? { workspace } : {}) });
                }}
                opening={where.opening}
                // Sent, or left in the box to send again: either way the app holds it no longer.
                onOpened={() => setWhere((w) => (w.screen === "session" && w.opening ? { screen: "session", id: w.id, ...(w.kind ? { kind: w.kind } : {}), ...(w.workspace ? { workspace: w.workspace } : {}) } : w))}
              />
            </Opened>
          )}
        </DraftContext.Provider>
      </main>
      {/* News from the organisation and what is new in this version, over whatever screen is up. */}
      <Notices auth={planeAuth} />
    </div>
  );
}
