// The person's browsers that take Web Push, on the Notifications page (troupe #1315, #1347):
// whether this browser is told with the app closed, and every browser of theirs the plane
// pushes to, each named as they like and removable. Removing one ends what is pushed to it;
// turning it on again there brings it back. Shown only where the plane sends Web Push; the
// list where the plane lists them (`push_devices`), the switch where this browser takes it.

import { useCallback, useEffect, useMemo, useState } from "react";
import type { JSX } from "react";
import { ago, deviceWords, errorText, planeKnowsWebPush } from "@troupe/client";
import type { AuthSession, PushAbout, PushDevice, PushSubscriptionWire } from "@troupe/client";
import { browserPush } from "../push";
import type { BrowserPush, PushState } from "../push";

/** Asking the plane about Web Push, as the person: whether it is on, and keeping, naming or forgetting a browser. */
export interface PushSource {
  about: () => Promise<PushAbout>;
  subscribe: (subscription: PushSubscriptionWire) => Promise<void>;
  unsubscribe: (endpoint: string) => Promise<void>;
  /** Forget one of the person's browsers by its id: nothing more is pushed to it. */
  remove: (id: string) => Promise<void>;
  /** Name one of them; empty clears it. The browsers after. */
  name: (id: string, name: string) => Promise<PushDevice[]>;
}

/** Web Push through the person's sign-in. A plane from before it says it is off rather than answering method_not_found. */
export function pushSource(auth: AuthSession): PushSource {
  return {
    about: async () => ((await planeKnowsWebPush(auth)) ? auth.plane.pushAbout(await auth.token()) : { enabled: false, public_key: null }),
    subscribe: async (subscription) => void (await auth.plane.pushSubscribe(await auth.token(), subscription)),
    unsubscribe: async (endpoint) => void (await auth.plane.pushUnsubscribe(await auth.token(), endpoint)),
    remove: async (id) => void (await auth.plane.pushRemove(await auth.token(), id)),
    name: async (id, name) => (await auth.plane.pushName(await auth.token(), id, name)).devices,
  };
}

const PUSH_NOTES: Partial<Record<PushState, string>> = {
  denied: "This browser's settings turn notifications off for Troupe, and it will not ask again. Turn them on there to have them here.",
};

/** One browser of the person's: its name, kept as they type it, and Remove. */
function Device({ device, source, onChanged }: { device: PushDevice; source: PushSource; onChanged: (devices: PushDevice[] | null) => void }): JSX.Element {
  const [name, setName] = useState(device.name ?? "");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const label = deviceWords(device);
  const act = (work: () => Promise<PushDevice[] | null>): void => {
    setBusy(true);
    setError(null);
    work()
      .then(onChanged, (e: unknown) => setError(errorText(e)))
      .finally(() => setBusy(false));
  };
  return (
    <li className="channel browser" aria-label={`The browser ${label}`}>
      <h3>
        {label} <span className="where">told through {device.service}, added {ago(device.added_at)}</span>
      </h3>
      <form
        className="handle"
        onSubmit={(e) => {
          e.preventDefault();
          act(() => source.name(device.id, name));
        }}
      >
        <label>
          What you call it <small>such as your phone or the laptop at home; empty names it by its browser</small>
          <input value={name} onChange={(e) => setName(e.target.value)} maxLength={60} spellCheck={false} autoComplete="off" aria-label={`A name for ${label}`} />
        </label>
        <button type="submit" disabled={busy}>
          Keep the name
        </button>
        <button
          type="button"
          disabled={busy}
          onClick={() =>
            act(async () => {
              await source.remove(device.id);
              return null;
            })
          }
        >
          Remove
        </button>
      </form>
      {error && (
        <p className="note error" role="alert">
          It did not change: {error}.
        </p>
      )}
    </li>
  );
}

/**
 * The page's section of browsers: this one's switch, where it takes Web Push, and every
 * browser of the person's the plane pushes to. Nothing where the plane has Web Push off.
 */
export function Devices({ source, browser }: { source: PushSource; browser?: BrowserPush | null }): JSX.Element | null {
  // This browser's own unless a test hands it one; asked once.
  const push = useMemo(() => (browser === undefined ? browserPush() : browser), [browser]);
  const [key, setKey] = useState<string | null>(null);
  const [state, setState] = useState<PushState | null>(null);
  const [devices, setDevices] = useState<PushDevice[] | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const reload = useCallback(async (): Promise<void> => {
    const about = await source.about();
    if (!about.enabled || !about.public_key) return;
    setKey(about.public_key);
    setDevices(about.devices ?? null);
  }, [source]);

  useEffect(() => {
    let alive = true;
    void source
      .about()
      .then(async (about) => {
        if (!about.enabled || !about.public_key) return;
        const now = push ? await push.state() : "unsupported";
        if (!alive) return;
        setKey(about.public_key);
        setDevices(about.devices ?? null);
        setState(now);
      })
      .catch(() => undefined);
    return () => {
      alive = false;
    };
  }, [push, source]);

  if (!key) return null;
  const here = push && state && state !== "unsupported";
  if (!here && devices === null) return null;

  const turn = async (on: boolean): Promise<void> => {
    if (!push) return;
    setBusy(true);
    setError(null);
    try {
      if (on) {
        const subscription = await push.subscribe(key);
        if (subscription === "denied") setState("denied");
        else {
          await source.subscribe(subscription);
          setState("on");
        }
      } else {
        const endpoint = await push.unsubscribe();
        if (endpoint) await source.unsubscribe(endpoint);
        setState("off");
      }
      await reload();
    } catch (e) {
      setError(errorText(e));
    } finally {
      setBusy(false);
    }
  };

  const note = state ? PUSH_NOTES[state] : undefined;
  return (
    <section className="notify devices">
      <h2 className="screen">With the app closed</h2>
      <p className="note">
        Your browsers that are told what you chose to hear of from your platform, even with Troupe closed: a phone that installed the app among them. What is pushed says what
        happened, never what a session said.
      </p>
      {here && (
        <div className="options">
          <button type="button" className="option" aria-pressed={state === "on"} disabled={busy} onClick={() => void turn(true)}>
            <span className="label">Tell this browser</span>
            <span className="consequence">A notification here even with Troupe closed, for each thing you chose above.</span>
          </button>
          <button type="button" className="option" aria-pressed={state !== "on"} disabled={busy} onClick={() => void turn(false)}>
            <span className="label">Only while it is open</span>
            <span className="consequence">You hear of it while Troupe is open, and find it in your list when you come back.</span>
          </button>
        </div>
      )}
      {note && <p className="note">{note}</p>}
      {error && (
        <p className="note error" role="alert">
          It did not change: {error}.
        </p>
      )}
      {devices &&
        (devices.length === 0 ? (
          <p className="note">No browser of yours is told yet. Open Troupe&apos;s web app in one, on a phone or a computer, and choose Tell this browser there.</p>
        ) : (
          <ul className="devices">
            {devices.map((d) => (
              <Device key={`${d.id}:${d.name ?? ""}`} device={d} source={source} onChanged={(after) => (after ? setDevices(after) : void reload().catch(() => undefined))} />
            ))}
          </ul>
        ))}
    </section>
  );
}
