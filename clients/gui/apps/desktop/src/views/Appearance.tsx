// Choosing a theme: once on first sign-in, and afterwards whenever you like.
//
// One screen, four cards, a light/dark control, and a sentence saying it can be
// changed later. Four rules from docs/design/themes/THEMES.md are what make it a
// ten-second screen rather than a puzzle, and each one is visible in the markup:
//
//   1. The default is preselected. Someone who presses Continue without reading gets
//      Afterglow and loses nothing. Skipping is allowed and means the same thing.
//   2. The previews are real. Each card shows the session row that needs you, an
//      approval and the cast — the three things a person looks at all day. Swatches
//      tell you nothing about whether you can work in a theme.
//   3. Light and dark is a separate control, not eight cards. Theme and mode are
//      different questions, and the mode control defaults to "follow my system".
//   4. The copy says it is changeable, which removes all the weight from the decision.
//
// Both screens here are the same two controls. The onboarding one adds a heading and a
// way out; the settings one applies as you click and has no buttons at all, because
// there is nothing to confirm.

import { useEffect, useState } from "react";
import type { JSX } from "react";
import { configKey, errorText, servesKeys } from "@troupe/client";
import type { DaemonClient } from "@troupe/client";
import { DEFAULT_DETAIL, isDetail } from "../frames";
import type { Detail } from "../frames";
import { useBackgroundSetting } from "../background";
import { useNotificationSetting } from "../notify";
import type { Permission } from "../notify";
import { DEFAULT_MODE, DEFAULT_THEME, MODES, THEMES } from "../theme";
import type { Mode, ThemeId } from "../theme";
import { Mask } from "./brand";
import { Pill } from "./bits";
import { useOpensOnLauncher } from "./Launcher";

export interface Appearance {
  theme: ThemeId;
  mode: Mode;
  resolved: "light" | "dark";
  setTheme: (t: ThemeId) => void;
  setMode: (m: Mode) => void;
}

/**
 * A theme, shown as the product rather than as a palette.
 *
 * The subtree carries its own `data-theme` *and* `data-mode`: a preview cannot inherit
 * "follow the system", so it is told in so many words what the rest of the screen
 * currently resolves to. Nothing inside is focusable — the card is the control.
 */
function Preview({ id, mode }: { id: ThemeId; mode: "light" | "dark" }): JSX.Element {
  return (
    <div className="preview" data-theme={id} data-mode={mode} aria-hidden="true">
      <ul className="rows">
        <li className="row is-waiting">
          <span className="subject">Rewrite the billing importer</span>
          <Pill status="waiting" />
        </li>
        <li className="row is-running">
          <span className="subject">Nightly dependency sweep</span>
          <Pill status="running" />
        </li>
      </ul>

      <div className="approval">
        <span className="question">Delete 14 rows from `invoices`?</span>
        <span className="answers">
          <span className="allow">Allow once</span>
          <span className="deny">Deny</span>
        </span>
      </div>

      <div className="cast">
        <Mask size={20} />
        <span className="ring" style={{ color: "var(--p2)" }}>
          JB
        </span>
        <span className="ring" style={{ color: "var(--p1)" }}>
          MS
        </span>
        <span className="micro">2 agents · 3 people</span>
      </div>
    </div>
  );
}

/** The three, as cards. Pressed is the one in use; there is no "apply". */
export function ThemeCards({ theme, resolved, setTheme }: Pick<Appearance, "theme" | "resolved" | "setTheme">): JSX.Element {
  return (
    <div className="themes">
      {THEMES.map((t) => (
        <button
          key={t.id}
          type="button"
          className="theme"
          aria-pressed={theme === t.id}
          onClick={() => setTheme(t.id)}
          title={`${t.name}: the colour reserved for "waiting for you" is ${t.reserved}`}
        >
          <Preview id={t.id} mode={resolved} />
          <span className="label">
            {t.name}
            {t.id === THEMES[0]!.id && <span className="micro"> · default</span>}
          </span>
          <span className="consequence">{t.blurb}</span>
        </button>
      ))}
    </div>
  );
}

/** Light or dark, or neither — which is the answer most people should keep. */
export function ModeChoice({ mode, setMode }: Pick<Appearance, "mode" | "setMode">): JSX.Element {
  return (
    <div className="options">
      {MODES.map((m) => (
        <button key={m.id} type="button" className="option" aria-pressed={mode === m.id} onClick={() => setMode(m.id)}>
          <span className="label">{m.label}</span>
          <span className="consequence">{m.consequence}</span>
        </button>
      ))}
    </div>
  );
}

/**
 * First sign-in.
 *
 * Skippable and pre-answered: a first-run screen that blocks on an aesthetic choice
 * teaches people that this product will waste their time. Whatever is selected has
 * already been applied — Continue only closes the screen — and Skip puts the default
 * back, for the person who pressed three cards to look at them and meant none of it.
 */
export function Onboarding({ name, appearance, onDone }: { name: string | null; appearance: Appearance; onDone: () => void }): JSX.Element {
  return (
    <main className="onboarding">
      <header>
        <h1>{name ? `Welcome, ${name}.` : "Welcome."}</h1>
        <p>
          Pick how Troupe looks. Every theme says the same things in the same places — one colour is reserved, in each of them, for work that
          has stopped and needs you. You can change this any time in Appearance.
        </p>
      </header>

      <Chooser {...appearance} />

      <footer>
        <button className="continue" onClick={onDone}>
          Continue
        </button>
        {/* Says what it does rather than only that it leaves: pressing it undoes
            anything pressed above, which is a surprise unless it is written down. */}
        <button
          className="link"
          onClick={() => {
            appearance.setTheme(DEFAULT_THEME);
            appearance.setMode(DEFAULT_MODE);
            onDone();
          }}
        >
          Skip — {THEMES[0]!.name}, following my system
        </button>
      </footer>
    </main>
  );
}

/**
 * The settings screen. Changing a theme applies immediately, with no reload and no
 * confirmation: it is an attribute on the document root and nothing more.
 */
export function AppearanceSettings({ daemon = null, ...props }: Appearance & { daemon?: DaemonClient | null }): JSX.Element {
  return (
    <>
      <header className="screen-head">
        <span className="count">Settings</span>
        <h1>Appearance</h1>
      </header>
      <div className="listing">
        <div className="appearance">
          <p>Yours alone. Other people in your sessions see them in their own theme, and nothing about a theme changes what anything means.</p>
          <Chooser {...props} />
          <Notifications />
          <Background />
          {daemon && <TranscriptDetail daemon={daemon} />}
          <Start />
        </div>
      </div>
    </>
  );
}

const PERMISSION_WORDS: Record<Permission, string | null> = {
  granted: null,
  default: "Troupe has not been allowed to show notifications yet. Choosing On asks.",
  denied: "Notifications are turned off for Troupe in this computer's or this browser's settings, and Troupe will not ask again. Turn them on there to have them here.",
  unsupported: "This browser cannot show notifications. The marker in the list and the line when you come back still say what happened.",
};

/**
 * Whether a session that finishes or asks while you are not looking says so with a
 * notification. Beside the appearance because it is the same kind of thing: yours, kept
 * on this computer, changing nothing about what anybody else sees.
 */
function Notifications(): JSX.Element {
  const { on, permission, setOn } = useNotificationSetting();
  const note = on ? PERMISSION_WORDS[permission] : null;
  return (
    <section className="notify">
      <h2 className="screen">Notifications</h2>
      <div className="options">
        <button type="button" className="option" aria-pressed={on} onClick={() => setOn(true)}>
          <span className="label">On</span>
          <span className="consequence">A notification when a session finishes a turn or asks you something while you are not looking at it.</span>
        </button>
        <button type="button" className="option" aria-pressed={!on} onClick={() => setOn(false)}>
          <span className="label">Off</span>
          <span className="consequence">Only the marker in the list, and the line at the top of a session when you come back to it.</span>
        </button>
      </div>
      {note && <p className="note">{note}</p>}
    </section>
  );
}

/**
 * What closing the window does, and whether the app starts at login: the desktop app's
 * alone, so a browser shows neither. Beside the notifications, which they are for.
 */
function Background(): JSX.Element | null {
  const setting = useBackgroundSetting();
  if (!setting) return null;
  const { keep, setKeep, atLogin, setAtLogin } = setting;
  return (
    <>
      <section className="background">
        <h2 className="screen">When you close the window</h2>
        <div className="options">
          <button type="button" className="option" aria-pressed={keep} onClick={() => setKeep(true)}>
            <span className="label">Keep running</span>
            <span className="consequence">Troupe stays in the tray, or the menu bar on a Mac, and goes on telling you what your sessions and triggers do. Quit it from there.</span>
          </button>
          <button type="button" className="option" aria-pressed={!keep} onClick={() => setKeep(false)}>
            <span className="label">Quit</span>
            <span className="consequence">Closing the window quits Troupe, and nothing tells you anything until you open it again.</span>
          </button>
        </div>
      </section>
      <section className="login">
        <h2 className="screen">When you log in</h2>
        <div className="options">
          <button type="button" className="option" aria-pressed={atLogin === true} disabled={atLogin === null} onClick={() => setAtLogin(true)}>
            <span className="label">Start Troupe</span>
            <span className="consequence">In the tray, with no window, so notifications reach you from the start.</span>
          </button>
          <button type="button" className="option" aria-pressed={atLogin === false} disabled={atLogin === null} onClick={() => setAtLogin(false)}>
            <span className="label">Wait to be opened</span>
            <span className="consequence">Troupe starts when you open it.</span>
          </button>
        </div>
      </section>
    </>
  );
}

/** The levels, in the terminal's words for them, and what each draws. */
const LEVELS: Array<{ level: Detail; says: string }> = [
  { level: "quiet", says: "A turn's answer, with its working as one line above it that opens the turn when pressed." },
  { level: "tools", says: "The answer and the turn's tool calls open, each with what came back; reasoning shut to its header." },
  { level: "everything", says: "Nothing shut: reasoning open and every result whole, which is what a bug report wants." },
];

/** Who chose the level, when it is not you. */
const SET_BY: Record<string, string> = {
  org: "Your organisation's settings choose",
  enforced: "Your organisation fixes",
  env: "An environment variable chooses",
  cli: "The daemon's command line chooses",
};

/**
 * How much of a turn a transcript draws open (`transcript.detail`, docs/design/frames.md
 * §4), in both clients: the daemon keeps it in your own settings, and the terminal reads the
 * same key. A failed call, an approval, a question and what follows a budget stop are open
 * at every level; a project's own file can set another level for its sessions;
 * and `/detail` in a session changes it for that session alone. Shown only where the
 * daemon keeps settings: with no daemon there is nowhere to keep it.
 */
function TranscriptDetail({ daemon }: { daemon: DaemonClient }): JSX.Element | null {
  const [shown, setShown] = useState<{ level: Detail; layer: string | null } | null>(null);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    let live = true;
    const read = (): void => {
      daemon
        .modelConfig()
        .then((config) => {
          if (!live) return;
          if (!servesKeys(config)) return setShown(null);
          const entry = configKey(config, "transcript.detail");
          setShown({ level: isDetail(entry?.value) ? entry.value : DEFAULT_DETAIL, layer: entry?.layer ?? null });
        })
        .catch(() => undefined);
    };
    read();
    const stop = daemon.onConfigChanged((changed) => {
      if (changed.keys.some((k) => k === "transcript" || k.startsWith("transcript."))) read();
    });
    return () => {
      live = false;
      stop();
    };
  }, [daemon]);

  if (!shown) return null;
  const choose = (level: Detail): void => {
    setError(null);
    setShown({ level, layer: "user" });
    daemon.setSetting("transcript.detail", level).catch((e: unknown) => setError(`Not kept: ${errorText(e)}`));
  };
  return (
    <section className="detail">
      <h2 className="screen">Transcript detail</h2>
      <div className="options">
        {LEVELS.map(({ level, says }) => (
          <button key={level} type="button" className="option" aria-pressed={shown.level === level} onClick={() => choose(level)}>
            <span className="label">{level}</span>
            <span className="consequence">{says}</span>
          </button>
        ))}
      </div>
      <p className="note">
        {shown.layer && shown.layer !== "user" && shown.layer !== "default" && <>{SET_BY[shown.layer] ?? `The ${shown.layer} settings choose`} this level, over yours. </>}
        In the desktop app and the terminal both. A failed call, an approval and a question are open at every level, a project's own settings can choose another level for its sessions, and /detail in a session changes it for that session alone.
      </p>
      {error && <p className="note error">{error}</p>}
    </section>
  );
}

/**
 * What the app opens on: the launcher, or the list. The launcher's own checkbox sets the
 * same thing; this is where it is turned back, since a person who skipped the launcher
 * no longer starts on it.
 */
function Start(): JSX.Element {
  const { on, setOn } = useOpensOnLauncher();
  return (
    <section className="opening">
      <h2 className="screen">When Troupe starts</h2>
      <div className="options">
        <button type="button" className="option" aria-pressed={on} onClick={() => setOn(true)}>
          <span className="label">Home</span>
          <span className="consequence">Start something, go back to what was open last, or see what is waiting for you, from one screen. The troupe mark in the rail opens it any time.</span>
        </button>
        <button type="button" className="option" aria-pressed={!on} onClick={() => setOn(false)}>
          <span className="label">Sessions</span>
          <span className="consequence">Straight to the list of every session. Home is still one press away, on the troupe mark.</span>
        </button>
      </div>
    </section>
  );
}

function Chooser(props: Appearance): JSX.Element {
  return (
    <div className="chooser">
      <section>
        <h2 className="screen">Theme</h2>
        <ThemeCards theme={props.theme} resolved={props.resolved} setTheme={props.setTheme} />
      </section>
      <section className="mode">
        <h2 className="screen">Light or dark</h2>
        <ModeChoice mode={props.mode} setMode={props.setMode} />
      </section>
    </div>
  );
}
