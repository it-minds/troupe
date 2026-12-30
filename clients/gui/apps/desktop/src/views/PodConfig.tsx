// The backstage's Configuration pane: what is in force in a team session on its pod, for
// administrators and support. The pod answers `config.get` naming the session over its own
// connection, with its worker profile's settings, what the platform enforces, the terms the
// session was created with and its repository's files.
//
// Shown, never edited: none of it is this computer's to write, and little of it is the
// owner's to act on. Three groups: the model and its provider, the organisation's policy
// (`managed_*`), and the runtime, everything else. Where a value comes from is said once,
// the profile, and a row says so only where it came from elsewhere. The keys listed are
// those something set, the rest being the defaults; the key is said set or not set, never
// masked. The tool rules are not here: the Tools pane has them beside the tools they name.
// The terminal UI's `/settings` shows the same in a pod session, and `troupe config
// --explain --session <id>` says it in a terminal.

import { useEffect, useState } from "react";
import type { JSX } from "react";
import { errorText, keySource } from "@troupe/client";
import type { ConfigKey, SessionConfig, SessionView } from "@troupe/client";
import { Loading, Table } from "./bits";

type Group = "model" | "policy" | "runtime";

const HEADINGS: Record<Group, string> = { model: "Model and provider", policy: "Organisation policy", runtime: "Runtime" };

/** The model's keys, in the order a reader asks about them. */
const MODEL_KEYS = ["provider", "base_url", "api_key", "auth", "max_tokens", "max_effort"];

function groupOf(key: string): Group {
  if (MODEL_KEYS.includes(key) || key.startsWith("models.")) return "model";
  if (key.startsWith("managed_")) return "policy";
  return "runtime";
}

const modelOrder = (key: string): number => (key.startsWith("models.") ? MODEL_KEYS.indexOf("max_tokens") - 0.5 : MODEL_KEYS.indexOf(key));

const shown = (value: unknown): string => (typeof value === "string" ? value : JSON.stringify(value));

/** The key as set or not set: never its mask, which says nothing. A `{env:VAR}` is what a file wrote for a variable with no value. */
function keyWords(k: ConfigKey): string {
  if (k.layer === "default" || k.value === null || k.value === undefined || k.value === "") return "not set";
  if (typeof k.value === "string" && k.value.startsWith("{env:")) return `not set: ${k.value} has no value`;
  return "set";
}

/** Whose a value is: what the pod sets of its own (`cli`) it names in its source, the platform, not a command line. */
const whose = (k: ConfigKey): string => (k.layer === "cli" && k.source ? k.source : keySource(k));

function Value({ k }: { k: ConfigKey }): JSX.Element {
  if (k.key === "api_key" || k.secret) return <>{keyWords(k)}</>;
  // What it runs on, which the pod shows only to someone who may steer it.
  if (k.withheld)
    return (
      <span className="muted" title="Shown to the people who can steer this session">
        {shown(k.value)}
      </span>
    );
  return <span className="token">{shown(k.value)}</span>;
}

export function PodConfig({ view, profile, onTools }: { view: SessionView | null; profile: string | null; onTools?: (() => void) | undefined }): JSX.Element {
  const [config, setConfig] = useState<SessionConfig | null>(null);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    if (!view) return;
    let live = true;
    view
      .config()
      .then((c) => live && setConfig(c))
      .catch((e: unknown) => live && setError(errorText(e)));
    return () => {
      live = false;
    };
  }, [view]);

  if (error) return <p className="note">The platform did not say what is in force in this session: {error}</p>;
  if (!config) return <Loading what="Reading what is in force in this session…" />;

  const listed = config.keys.filter((k) => k.layer !== "default" || k.key === "api_key");
  const groups = (["model", "policy", "runtime"] as const)
    .map((g) => ({ g, keys: listed.filter((k) => groupOf(k.key) === g) }))
    .map(({ g, keys }) => ({ g, keys: g === "model" ? [...keys].sort((a, b) => modelOrder(a.key) - modelOrder(b.key)) : keys }))
    .filter(({ keys }) => keys.length > 0);

  return (
    <>
      <p className="note">
        For administrators and support. Everything comes from {profile ? <>the profile <span className="mono">{profile}</span></> : "the profile"} unless a row says otherwise. Nothing here changes it.
      </p>
      {groups.map(({ g, keys }) => (
        <div key={g} className="config-group">
          <h4>{HEADINGS[g]}</h4>
          <Table head={["Setting", "Value"]}>
            {keys.map((k) => (
              <tr key={k.key}>
                <td>
                  <code>{k.key}</code>
                </td>
                <td title={k.withheld || k.key === "api_key" || k.secret ? undefined : shown(k.value)}>
                  <Value k={k} />
                  {k.layer !== "profile" && k.layer !== "default" && <div className="micro muted">{whose(k)}</div>}
                </td>
              </tr>
            ))}
          </Table>
        </div>
      ))}
      <p className="muted micro">
        The tool rules are on Tools, beside the tools they name.
        {onTools && (
          <button type="button" className="link" onClick={onTools}>
            Open Tools
          </button>
        )}
      </p>
      {config.warnings.map((w) => (
        <p key={w} className="note">
          {w}
        </p>
      ))}
    </>
  );
}
