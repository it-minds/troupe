// What Troupe tells you while you are not looking, an event at a time (troupe #1329).
//
// Four questions, each its own section, in the order a person meets them:
//
//   1. Does this computer show notifications at all. The one switch there used to be,
//      which is this computer's and stays so: the OS or the browser has a say in it, and
//      what it says is written under it.
//   2. What you hear of from your platform: its sessions and the triggers that name you.
//      Kept with your account, so the choice is the same in every Troupe app you sign in
//      to. Shown where you are signed in to a platform that keeps it.
//   2b. Its chat channels (troupe #1346): each webhook channel an administrator made for
//      the organisation or one of your teams, off until you turn an event on there unless
//      it was made on for everybody, with your handle there and a test sent to it.
//   3. What your platform sent you, and whether it reached you (troupe #1345): its last
//      notifications, each with where it went and how it ended, and why where it did not.
//      Shown where the platform sends its sessions' news itself and records it; nobody
//      else reads it.
//   4. What you hear of from the sessions on this computer. Kept here, since they need no
//      sign-in to be heard. With a platform from before it kept any, its news is chosen
//      here as well, and the section says so and lists a trigger's runs too.
//
// A row is one event and one button: pressed is told, and pressing it again is not. A
// choice applies as it is pressed, as every setting here does; one the platform did not
// keep goes back to what it was, with the reason under the rows.

import { useState } from "react";
import type { JSX } from "react";
import { DELIVERY_STATE_WORDS, NOTIFY_EVENTS, NOTIFY_EVENT_WORDS, SESSION_EVENTS, ago, errorText, instanceWords, wantsNotification } from "@troupe/client";
import type { AuthSession, Delivery, NotifyChoices, NotifyEvent, PlaneWebhook } from "@troupe/client";
import { useNotificationChoices, useNotificationSetting, usePlaneDeliveries, usePlaneWebhooks } from "../notify";
import type { Permission, PlaneWebhooks } from "../notify";

const PERMISSION_WORDS: Record<Permission, string | null> = {
  granted: null,
  default: "Troupe has not been allowed to show notifications yet. Choosing On asks.",
  denied: "Notifications are turned off for Troupe in this computer's or this browser's settings, and Troupe will not ask again. Turn them on there to have them here.",
  unsupported: "This browser cannot show notifications. The marker in the list and the line when you come back still say what happened.",
};

/** One event's row in a section: told while pressed. */
function Rows({ events, choices, busy, set }: { events: readonly NotifyEvent[]; choices: NotifyChoices; busy?: NotifyEvent | null; set: (event: NotifyEvent, on: boolean) => void }): JSX.Element {
  return (
    <div className="options">
      {events.map((event) => {
        const on = wantsNotification(choices, event);
        return (
          <button key={event} type="button" className="option" data-event={event} aria-pressed={on} disabled={busy === event} onClick={() => set(event, !on)}>
            <span className="kicker">{on ? "On" : "Off"}</span>
            <span className="label">{NOTIFY_EVENT_WORDS[event].label}</span>
            <span className="consequence">{NOTIFY_EVENT_WORDS[event].says}</span>
          </button>
        );
      })}
    </div>
  );
}

/**
 * One chat channel: its events, each posted there while pressed; what it names the person
 * by; and a sample sent to it now. A channel that is gone says so, and takes no test.
 */
function Channel({ webhook, hooks }: { webhook: PlaneWebhook; hooks: PlaneWebhooks }): JSX.Element {
  const [busy, setBusy] = useState<NotifyEvent | null>(null);
  const [handle, setHandle] = useState(webhook.handle ?? "");
  const [said, setSaid] = useState<{ tone: "note" | "error"; text: string } | null>(null);
  const [testing, setTesting] = useState(false);
  const fail = (e: unknown) => setSaid({ tone: "error", text: `It did not change: ${errorText(e)}.` });
  const where = webhook.scope === "team" ? `the team ${webhook.team ?? ""}'s channel` : "the organisation's channel";
  return (
    <section className="channel" aria-label={`The channel ${webhook.name}`}>
      <h3>
        {webhook.name} <span className="where">{where}</span>
        {webhook.state === "gone" && <span className="gone"> · Gone: it answered that it no longer exists, and nothing is posted to it until an administrator gives it a new address.</span>}
      </h3>
      <div className="options">
        {NOTIFY_EVENTS.map((event) => {
          const on = webhook.events[event];
          return (
            <button
              key={event}
              type="button"
              className="option"
              data-event={event}
              aria-pressed={on}
              disabled={busy === event}
              onClick={() => {
                setBusy(event);
                setSaid(null);
                hooks
                  .choose(webhook.name, event, !on)
                  .catch(fail)
                  .finally(() => setBusy(null));
              }}
            >
              <span className="kicker">{on ? "On" : "Off"}</span>
              <span className="label">{NOTIFY_EVENT_WORDS[event].label}</span>
              <span className="consequence">Posted to {webhook.name}, which others in it read.</span>
            </button>
          );
        })}
      </div>
      <form
        className="handle"
        onSubmit={(e) => {
          e.preventDefault();
          setSaid(null);
          hooks.setHandle(webhook.name, handle).then(() => setSaid({ tone: "note", text: handle.trim() ? `${webhook.name} names you as ${handle.trim()}.` : `${webhook.name} names you by your name alone.` }), fail);
        }}
      >
        <label>
          Your handle there <small>on Slack your member ID as {"<@U0123ABC>"}, on Teams your sign-in address; empty names you by your name alone</small>
          <input value={handle} onChange={(e) => setHandle(e.target.value)} spellCheck={false} autoComplete="off" aria-label={`Your handle on ${webhook.name}`} />
        </label>
        <button type="submit">Keep it</button>
        <button
          type="button"
          disabled={testing || webhook.state === "gone"}
          onClick={() => {
            setTesting(true);
            setSaid(null);
            hooks
              .test(webhook.name)
              .then(
                (r) => setSaid(r.delivered ? { tone: "note", text: `${webhook.name} took a sample, naming you.` } : { tone: "error", text: `${webhook.name} did not take the sample: ${r.reason ?? "no reason given"}.` }),
                (e: unknown) => setSaid({ tone: "error", text: `No sample was sent: ${errorText(e)}.` }),
              )
              .finally(() => setTesting(false));
          }}
        >
          {testing ? "Sending…" : "Send me a test"}
        </button>
      </form>
      {said && (
        <p className={said.tone === "error" ? "note error" : "note"} role={said.tone === "error" ? "alert" : "status"}>
          {said.text}
        </p>
      )}
    </section>
  );
}

/** The platform's last notifications to the person, newest first: what, where, and how each ended. */
function Sent({ deliveries }: { deliveries: Delivery[] }): JSX.Element {
  if (deliveries.length === 0) return <p className="note">Nothing yet. Each notification your platform sends you is listed here, with whether it reached you.</p>;
  return (
    <ul className="deliveries">
      {deliveries.map((d) => (
        <li key={d.id} className="delivery" data-state={d.state}>
          <span className="label">
            {NOTIFY_EVENT_WORDS[d.event]?.label ?? d.event}
            {d.trigger ? ` · ${d.trigger}` : ""}
          </span>
          <span className="where">
            {DELIVERY_STATE_WORDS[d.state] ?? d.state} {instanceWords(d.instance)}
            {d.state !== "delivered" && d.state !== "pending" && d.reason ? `: ${d.reason}` : ""}
          </span>
          <span className="when">{ago(d.at)}</span>
        </li>
      ))}
    </ul>
  );
}

/**
 * The page. `auth` is the sign-in, null for an install with no platform or working without
 * one; `local` is whether this install has sessions of its own, which a browser told of no
 * daemon has not.
 */
export function NotificationSettings({ auth, local }: { auth: AuthSession | null; local: boolean }): JSX.Element {
  const { on, permission, setOn } = useNotificationSetting();
  const { plane, local: here, setPlane, setLocal } = useNotificationChoices(auth);
  const sent = usePlaneDeliveries(auth);
  const hooks = usePlaneWebhooks(auth);
  const [busy, setBusy] = useState<NotifyEvent | null>(null);
  const [error, setError] = useState<string | null>(null);
  const note = on ? PERMISSION_WORDS[permission] : null;
  // A platform that keeps no choices sends every run it is asked to, and its sessions' news
  // has nowhere else to be chosen: this computer's rows cover both.
  const hereToo = Boolean(auth) && !plane;

  const choosePlane = (event: NotifyEvent, next: boolean): void => {
    setBusy(event);
    setError(null);
    setPlane(event, next)
      .catch((e: unknown) => setError(errorText(e)))
      .finally(() => setBusy(null));
  };

  return (
    <>
      <header className="screen-head">
        <span className="count">Settings</span>
        <h1>Notifications</h1>
      </header>
      <div className="listing">
        <div className="appearance notifications">
          <p>
            What Troupe tells you while you are not looking at it. A notification says what happened and opens its session when you press it; it never
            carries what the session said.
          </p>
          <section className="notify here">
            <h2 className="screen">On this computer</h2>
            <div className="options">
              <button type="button" className="option" aria-pressed={on} onClick={() => setOn(true)}>
                <span className="label">On</span>
                <span className="consequence">This computer shows a notification for each thing you chose below.</span>
              </button>
              <button type="button" className="option" aria-pressed={!on} onClick={() => setOn(false)}>
                <span className="label">Off</span>
                <span className="consequence">Nothing is shown here, whatever is chosen below: only the marker in the list, and the line at the top of a session when you come back to it.</span>
              </button>
            </div>
            {note && <p className="note">{note}</p>}
          </section>
          {plane && (
            <section className="notify events from-plane">
              <h2 className="screen">From your platform</h2>
              <p className="note">Kept with your account: the same in every Troupe app you sign in to. A trigger tells you only where its author named you; here you say whether you want to hear it.</p>
              <Rows events={NOTIFY_EVENTS} choices={plane} busy={busy} set={choosePlane} />
              {error && (
                <p className="note error" role="alert">
                  It did not change: {error}.
                </p>
              )}
            </section>
          )}
          {plane && hooks.webhooks && hooks.webhooks.length > 0 && (
            <section className="notify events chat">
              <h2 className="screen">In a chat channel</h2>
              <p className="note">
                Channels an administrator made for the organisation or a team of yours. Each is off until you turn an event on, unless it was made on for everybody who has not
                chosen; what is posted there says what happened, never what the session said.
              </p>
              {hooks.webhooks.map((w) => (
                <Channel key={w.name} webhook={w} hooks={hooks} />
              ))}
            </section>
          )}
          {plane && sent && (
            <section className="notify sent">
              <h2 className="screen">What your platform sent you</h2>
              <p className="note">Your platform sends these itself and records whether each one reached you, in the app, in your browser or in a chat channel. Only you see this list.</p>
              <Sent deliveries={sent} />
            </section>
          )}
          {(local || hereToo) && (
            <section className="notify events from-here">
              <h2 className="screen">{hereToo ? "From this computer and your platform" : "From the sessions on this computer"}</h2>
              <p className="note">
                {hereToo
                  ? "Kept on this computer. Your platform does not keep these choices yet, so what it tells you is chosen here too, for this computer alone."
                  : "Kept on this computer, and heard whether or not you are signed in."}
              </p>
              <Rows events={hereToo ? NOTIFY_EVENTS : SESSION_EVENTS} choices={here} set={setLocal} />
            </section>
          )}
        </div>
      </div>
    </>
  );
}
