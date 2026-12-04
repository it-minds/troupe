// The connect screen. It says three things before anything else happens: which plane,
// who the identity provider is, and where this build is keeping the one long-lived
// secret it holds — because a browser build keeps it somewhere weaker than a desktop
// shell does, and that is the person's business, not a footnote.
//
// Two sign-ins, and the host decides which. A browser is sent to the provider and comes
// back with a code (authorization code + PKCE); anything without a redirect to come back
// from shows a code to type somewhere else (the device grant). The difference is not a
// preference — Microsoft Entra refuses a browser's request for a device code outright,
// and a page cannot even be told why.
//
// The address is asked once. A first run that chose a plane has recorded it (the
// `planeUrl` preference, which a sign-in keeps too), and finishing that run signs in there
// straight away: the field is filled and the provider's page, or its code, comes next. With
// a code, the shell opens the provider's page for it too.
//
// And a door that is not a sign-in at all. Where this host can reach the daemon on this
// computer, "Use this computer only" skips the plane for good (until the setting says
// otherwise), and a plane that does not answer is offered the same way out for now,
// rather than a sign-in screen that can only fail.

import { useEffect, useState } from "react";
import type { JSX } from "react";
import { AuthSession, PlaneUnreachableError, errorText, hostOf, planeAddress, unregisteredRedirect } from "@troupe/client";
import type { DeviceAuthorization, Discovery } from "@troupe/client";
import { copyText } from "../clipboard";
import { throughTheGate } from "../mode";
import { capabilities, likelyPlaneUrl, prefs, redirectUri, shell, tokenStore } from "../shell";
import { Wordmark } from "./brand";

/**
 * An `AuthSession` for this host. The shell, when there is one, supplies the credential
 * store, HTTP from outside the webview, and which sign-in it can actually complete —
 * a webview looks like a browser to the inference and has no redirect to come back to.
 * Every request it makes goes through the local-only gate (`mode.ts`).
 */
export function newSession(planeUrl: string): AuthSession {
  const host = shell();
  return new AuthSession({
    planeUrl,
    store: tokenStore(),
    fetchImpl: throughTheGate(host?.fetchImpl ?? globalThis.fetch),
    // A request the shell makes outside the webview carries no origin, so no allowlist
    // can be what refused it, and the sentence for a silent plane must not say one did.
    ...(host?.fetchImpl ? { origin: null } : {}),
    ...(host?.signInFlow ? { flow: host.signInFlow } : {}),
  });
}

const SECRETS: Record<string, string> = {
  "config-file": "Your sign-in is kept in your Troupe config directory, readable by your account alone, and shared with troupe in the terminal and the daemon on this computer.",
  "os-keychain": "Your sign-in is kept in this computer's credential store.",
  "browser-storage":
    "This is the browser version. Your sign-in is kept in this browser, where anything else running on this address could read it. The desktop app keeps it in the computer's own credential store.",
  memory: "Nothing can be saved here, so you will be asked to sign in again next time.",
};

export function SignIn({
  linkFor = null,
  note = null,
  signInNow = false,
  onSignedIn,
  onLocalOnly,
  onOffline,
}: {
  /**
   * A `troupe://` link named this plane: the field is filled with it and the sentence asks,
   * and nothing is sent to it until the person presses Sign in. A sign-in kept for another
   * plane is not restored meanwhile, since the person asked for this one.
   */
  linkFor?: { plane: string; sentence: string } | null;
  /** A link that was not followed, said in a line. */
  note?: string | null;
  /**
   * The first run has just named the plane and the person pressed "Finish and sign in":
   * sign in to the address it recorded rather than ask for it again.
   */
  signInNow?: boolean;
  onSignedIn: (auth: AuthSession) => void;
  /** "Use this computer only": turn the setting on, and never ask about a plane again. */
  onLocalOnly: () => void;
  /** The plane did not answer: work on this computer until it does. */
  onOffline: () => void;
}): JSX.Element {
  const [planeUrl, setPlaneUrl] = useState(() => linkFor?.plane ?? prefs.get("planeUrl", likelyPlaneUrl()));
  const [device, setDevice] = useState<DeviceAuthorization | null>(null);
  const [discovery, setDiscovery] = useState<Discovery | null>(null);
  const [status, setStatus] = useState("");
  const [error, setError] = useState<string | null>(null);
  // Not the same as an error: a plane that answered "no" wants a different sign-in, and
  // one that did not answer at all wants somewhere else to work in the meantime.
  const [unreachable, setUnreachable] = useState(false);
  const [busy, setBusy] = useState(false);
  const [restoring, setRestoring] = useState(true);
  const caps = capabilities();

  // Two things happen on load, in this order: finish a sign-in the provider is sending
  // back, or sign back in from what the store already holds. Either way, no questions.
  // Then, when the first run has just said where, the sign-in there starts by itself.
  useEffect(() => {
    let live = true;
    const url = prefs.get("planeUrl", likelyPlaneUrl());
    const returning = AuthSession.returning;
    // A link's plane is asked about first; a sign-in kept for that same plane is restored,
    // since the person signed in there before, and one kept for another is left alone.
    if (!url || (linkFor && !returning && !samePlane(url, linkFor.plane))) {
      setRestoring(false);
      return;
    }
    const auth = newSession(url);

    (async () => {
      if (returning) {
        setStatus("Finishing your sign-in…");
        const credential = await auth.completeRedirectSignIn();
        if (credential) return auth;
      }
      return (await auth.restore()) ? auth : null;
    })()
      .then((signedIn) => {
        if (!live) return;
        if (signedIn) return onSignedIn(signedIn);
        setRestoring(false);
        if (signInNow && !linkFor) void signIn(url);
      })
      .catch((e: unknown) => {
        if (!live) return;
        setError(failureText(e));
        setUnreachable(e instanceof PlaneUnreachableError);
        setRestoring(false);
      });

    return () => {
      live = false;
    };
  }, [onSignedIn, signInNow]);

  // What became of the device link: why the browser could not be opened for it, or that
  // it was copied. A click that does nothing is the one thing this screen must not do,
  // since the link is the whole sign-in.
  const [link, setLink] = useState<string | null>(null);
  const deviceLink = (code: DeviceAuthorization): string => code.verification_uri_complete ?? code.verification_uri;
  const openDevice = (code: DeviceAuthorization): void => {
    const open = shell()?.openExternal;
    if (!open) return;
    setLink(null);
    open(deviceLink(code)).catch((e: unknown) => setLink(`Your browser could not be opened for it: ${errorText(e)} Copy the link and open it yourself.`));
  };
  const copyDevice = async (code: DeviceAuthorization): Promise<void> => {
    try {
      await copyText(deviceLink(code));
      setLink("Link copied.");
    } catch (e) {
      setLink(`Not copied: ${errorText(e)}`);
    }
  };

  const signIn = async (url: string = planeUrl): Promise<void> => {
    setBusy(true);
    setError(null);
    setUnreachable(false);
    setDevice(null);
    setLink(null);
    prefs.set("planeUrl", url);
    const auth = newSession(url);
    try {
      const found = await auth.discover();
      setDiscovery(found);

      if (auth.preferredFlow === "redirect") {
        setStatus(`Taking you to ${hostOf(found.issuer)}…`);
        // `select_account` rather than a silent sign-in: on a shared machine the last
        // account is not reliably the one the person means, and being asked is cheap.
        const { url } = await auth.beginRedirectSignIn({ prompt: "select_account", redirectUri: redirectUri() });
        globalThis.location.assign(url);
        return; // this tab is leaving
      }

      // The code is shown, and the provider's page is opened for it where a shell can open
      // one: the sign-in was asked for, by the button or by a first run's finish, and the
      // link stays for opening it again.
      await auth.signIn({
        onDeviceCode: (code) => {
          setDevice(code);
          openDevice(code);
        },
        onStatus: setStatus,
      });
      onSignedIn(auth);
    } catch (e) {
      setError(failureText(e));
      setUnreachable(e instanceof PlaneUnreachableError);
      setDevice(null);
    } finally {
      setBusy(false);
      setStatus("");
    }
  };

  if (restoring) return <main className="centred muted">{status || "Signing you back in…"}</main>;

  return (
    <main className="signin">
      <header className="stack">
        <span className="screen">A company of agents</span>
        <Wordmark size={44} />
        <p>Sign in to see your team's sessions, and answer what is waiting for you.</p>
      </header>

      {linkFor && (
        <section className="banner ready" role="status" aria-label="A link">
          <p>{linkFor.sentence}</p>
        </section>
      )}
      {note && (
        <section className="banner offline" role="status">
          <p>{note}</p>
        </section>
      )}

      <form
        onSubmit={(e) => {
          e.preventDefault();
          void signIn();
        }}
      >
        <label>
          Where your team's Troupe is
          <input
            value={planeUrl}
            onChange={(e) => setPlaneUrl(e.target.value)}
            placeholder="https://troupe.example.com"
            spellCheck={false}
            disabled={busy}
          />
        </label>
        <button type="submit" className="primary" disabled={busy || !planeUrl.trim()}>
          {busy ? status || "Signing in…" : "Sign in"}
        </button>
      </form>

      {device && (
        <section className="device">
          <p>
            Open{" "}
            <a
              href={deviceLink(device)}
              target="_blank"
              rel="noreferrer noopener"
              onClick={(e) => {
                // A webview does nothing with target="_blank", and this link is the
                // whole device grant. Where there is a shell, hand it over.
                if (!shell()?.openExternal) return;
                e.preventDefault();
                openDevice(device);
              }}
            >
              {/* The whole link, code and all where the provider gives one, so that
                  copying it by hand loses nothing. */}
              {deviceLink(device)}
            </a>
            {device.verification_uri_complete ? " (the code is in it)" : " and enter this code:"}
          </p>
          <code className="usercode">{device.user_code}</code>
          <p className="actions">
            <button type="button" className="link" onClick={() => void copyDevice(device)}>
              Copy link
            </button>
          </p>
          {link && <p className={link === "Link copied." ? "muted" : "note error"}>{link}</p>}
          <p className="muted">{status}</p>
        </section>
      )}

      {error && <SignInError message={error} onRetry={unreachable && !busy && planeUrl.trim() ? () => void signIn() : null} />}

      {/* Only where this host can reach the daemon: a door into a room with nothing in
          it is not a door. A browser served by the plane has none; a desktop shell, or a
          development build that was told where the daemon is, has one. */}
      {caps.localSessions && (
        <div className="options">
          {unreachable && (
            <button type="button" className="option" onClick={onOffline}>
              <span className="label">Continue on this computer</span>
              <span className="consequence">
                For now. The sessions here keep working, and Troupe goes back to {hostOf(planeUrl)} by itself when it answers again, with
                your sign-in as it was.
              </span>
            </button>
          )}
          <button type="button" className="option" onClick={onLocalOnly}>
            <span className="label">Use this computer only</span>
            <span className="consequence">
              No sign-in and no platform. Sessions run here, on your own model keys, and nothing is sent to a plane. You can change it on
              This computer.
            </span>
          </button>
        </div>
      )}

      <footer>
        {discovery && <p>You will sign in with {hostOf(discovery.issuer)}.</p>}
        <p>{SECRETS[caps.secrets]}</p>
        {!caps.localSessions && (
          <p>
            Sessions running on this computer show here once <code className="mono">troupe-daemon open</code> has connected this page to
            them.
          </p>
        )}
      </footer>
    </main>
  );
}

/** What the app says when it starts with no network, as the installed app does from the worker's copy of it (troupe #1420). */
export const NEEDS_PLATFORM = "Troupe needs your platform, and this device is offline.";

/**
 * A sign-in that failed, in words: a plane that did not answer while the device has no
 * network is the network, not the address or the plane, and the sentence says only that.
 */
function failureText(e: unknown): string {
  return e instanceof PlaneUnreachableError && globalThis.navigator?.onLine === false ? NEEDS_PLATFORM : errorText(e);
}

/**
 * The two failures worth explaining rather than printing.
 *
 * A provider that refuses the redirect says so in the URL it sends back, and the two
 * reasons it gives are both a registration problem that no amount of retrying fixes —
 * so the message says what to register instead of inviting another attempt.
 */
function SignInError({ message, onRetry }: { message: string; onRetry: (() => void) | null }): JSX.Element {
  const origin = redirectUri() || "this address";
  const unregistered = unregisteredRedirect(message);

  return (
    <section className="banner error copy" role="alert">
      <p>{message}</p>
      {/* A plane that did not answer may answer the next time; asking again is the whole retry. */}
      {onRetry && (
        <p className="actions">
          <button type="button" onClick={onRetry}>
            Try again
          </button>
        </p>
      )}
      {unregistered && (
        <p>
          The identity provider does not know this address. Register <code>{origin}</code> as a{" "}
          <strong>single-page application</strong> redirect URI on the application this plane signs in with — for Microsoft Entra that is
          Authentication → Add a platform → Single-page application, not Web.
        </p>
      )}
    </section>
  );
}

function samePlane(a: string, b: string): boolean {
  return (planeAddress(a) ?? a) === (planeAddress(b) ?? b);
}
