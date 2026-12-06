// Which model a session on this computer talks to.
//
// The daemon keeps these settings in a file of its own, and this window has no way to
// touch a file — deliberately — so the panel is a form over three daemon methods:
// `config.get` to fill it, `config.models` to find out what a provider offers before
// anything is kept, and `config.set` to keep it. The rules about what an empty field
// means live in `@troupe/client`, where a test can see them; this is the screen. The
// provider types it offers are the daemon's too (`provider_types`, troupe #658), and each
// asks what it needs: an address that only the person knows is required, and a provider
// that takes no key is asked for none.
//
// The key is the one thing that only ever travels one way. It is typed, sent, and never
// shown again: the daemon answers whether one is saved, not what it is, and the field
// is empty every time the panel is opened. An empty field on save keeps the saved key,
// so saving a model change never asks for the key again, and removing one is a separate
// button that says it removes it.
//
// The terminal UI sets the same settings through the same daemon (troupe #57), and the
// daemon says so to every client (`config.changed`): the panel reads them again, and the
// form follows unless somebody is part way through editing it, who is told instead.

import { useEffect, useMemo, useRef, useState } from "react";
import type { JSX } from "react";
import {
  MODEL_ROLES,
  applyClientDefaults,
  keyHelp,
  keyHelpUrl,
  providesKey,
  clientDefaults,
  configSetParams,
  describeOffer,
  describeOverride,
  discoveryParams,
  formFromConfig,
  modelConfigError,
  providerTypes,
} from "@troupe/client";
import type { AuthSession, ClientDefaults, DaemonClient, ModelConfig, ModelDiscovery, ModelForm, ModelRole, ProviderTypeInfo } from "@troupe/client";
import { useMarkDraft } from "../draft";
import { Failed, Loading, Pill } from "./bits";

/**
 * What the address field says for a type (troupe #658): required where the address is only
 * the person's to know, its default where it is a server of theirs, and otherwise the
 * vendor's own, which a gateway speaking its API stands in for.
 */
function addressHint(type: ProviderTypeInfo | undefined): string {
  if (!type) return "optional — leave empty for the provider's own";
  if (type.url === "required") return `required — your ${type.label} resource's own address`;
  if (type.url === "server") return `optional — leave empty for ${type.default_url ?? "the server on this computer"}`;
  return `optional — leave empty for ${type.label}'s own, or a gateway's that speaks its API`;
}

const ROLES: Record<ModelRole, { label: string; hint: string }> = {
  default: { label: "Main model", hint: "does the editing — usually the capable, expensive one" },
  cheap: { label: "Cheap model", hint: "exploring, summarising, and /ask" },
  expensive: { label: "Heaviest work", hint: "optional — for the hardest problems" },
};

const KEY_SOURCES: Record<string, string> = {
  file: "Key saved",
  env: "Key from an environment variable",
  opencode: "Key from OpenCode's settings",
  organisation: "Key from your organisation",
};

/**
 * The organisation's word on where a key comes from, beside the key field: an address
 * as a link, anything else as it was written. Nothing where it says nothing.
 */
function KeyHelp({ org, saved }: { org: ClientDefaults | null; saved: ModelConfig }): JSX.Element | null {
  const help = keyHelp(org) ?? saved.key_help?.trim() ?? null;
  if (!help) return null;
  const url = keyHelpUrl(help);
  return (
    <p className="note" data-testid="key-help">
      Where a key comes from, says your organisation:{" "}
      {url ? (
        <a href={url} target="_blank" rel="noreferrer">
          {url}
        </a>
      ) : (
        help
      )}
    </p>
  );
}

function sameForm(a: ModelForm, b: ModelForm): boolean {
  return JSON.stringify(a) === JSON.stringify(b);
}

export function Models({ client, auth }: { client: DaemonClient; auth: AuthSession | null }): JSX.Element {
  const [saved, setSaved] = useState<ModelConfig | null>(null);
  const markDraft = useMarkDraft();
  const [form, setForm] = useState<ModelForm | null>(null);
  const [readError, setReadError] = useState<string | null>(null);
  const [discovery, setDiscovery] = useState<ModelDiscovery | null>(null);
  const [org, setOrg] = useState<ClientDefaults | null>(null);
  const [busy, setBusy] = useState<"discovering" | "saving" | "removing" | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [outcome, setOutcome] = useState<{ text: string; done: boolean } | null>(null);

  useEffect(() => {
    let live = true;
    client
      .modelConfig()
      .then((c) => {
        if (!live) return;
        setSaved(c);
        setForm(formFromConfig(c));
      })
      .catch((e: unknown) => live && setReadError(modelConfigError(e)));
    return () => {
      live = false;
    };
  }, [client]);

  // What is saved and what is on screen now, for a change that arrives from elsewhere.
  const current = useRef({ saved, form });
  current.current = { saved, form };

  useEffect(() => {
    let live = true;
    const stop = client.onConfigChanged(() => {
      client
        .modelConfig()
        .then((next) => {
          if (!live) return;
          const { saved: before, form: shown } = current.current;
          const theirs = formFromConfig(next);
          setSaved(next);
          // Already on screen: this panel's own save, or nothing it shows.
          if (shown === null || sameForm(shown, theirs)) return;
          if (before !== null && sameForm(shown, formFromConfig(before))) setForm(theirs);
          else setOutcome({ done: false, text: "Changed in another window or the terminal. Save keeps what is on screen; reopen this to see theirs." });
        })
        .catch(() => undefined);
    });
    return () => {
      live = false;
      stop();
    };
  }, [client]);

  // Asked up front rather than on click, so the button only exists when there is
  // something behind it. A plane too old to know the method, or one that is not
  // answering, is the same as an organisation with no defaults: no button.
  useEffect(() => {
    if (!auth) return;
    let live = true;
    clientDefaults((m, p) => auth.rpc(m, p))
      .then((d) => live && setOrg(d))
      .catch(() => live && setOrg(null));
    return () => {
      live = false;
    };
  }, [auth]);

  const offered = useMemo(() => new Map((discovery?.models ?? []).map((m) => [m.id, m])), [discovery]);

  if (readError) {
    return (
      <section className="group">
        <h3>Models</h3>
        <Failed error={readError} />
      </section>
    );
  }
  if (!saved || !form) {
    return (
      <section className="group">
        <h3>Models</h3>
        <Loading what="Reading the model settings…" />
      </section>
    );
  }

  const edit = (changes: Partial<ModelForm>): void => {
    setForm({ ...form, ...changes });
    setOutcome(null);
  };
  const editRole = (role: ModelRole, value: string): void => edit({ models: { ...form.models, [role]: value } });

  const act = async (what: NonNullable<typeof busy>, run: () => Promise<void>): Promise<void> => {
    setBusy(what);
    setError(null);
    setOutcome(null);
    try {
      await run();
    } catch (e) {
      setError(modelConfigError(e));
    } finally {
      setBusy(null);
    }
  };

  const discover = () =>
    act("discovering", async () => {
      setDiscovery(await client.discoverModels(discoveryParams(form)));
    });

  // Both keep whatever the daemon answers as the new starting point, so the form is
  // what is saved and the key field is empty again.
  const save = () =>
    act("saving", async () => {
      const next = await client.setModelConfig(configSetParams(form));
      setSaved(next);
      setForm(formFromConfig(next));
      setOutcome({ done: true, text: "The next session you start uses these settings; nothing needs restarting." });
    });

  // From what is saved, not from the form: removing the key should not also keep
  // whatever half-finished edit happens to be on screen.
  const removeKey = () =>
    act("removing", async () => {
      const next = await client.setModelConfig(configSetParams(formFromConfig(saved), { removeKey: true }));
      setSaved(next);
      setForm({ ...form, apiKey: "" });
      setOutcome({ done: true, text: "The saved key is gone. Sessions need a new one before they can reach a model." });
    });

  const useOrg = (): void => {
    if (!org) return;
    markDraft();
    edit(applyClientDefaults(form, org));
    setDiscovery(null);
    setOutcome({
      done: false,
      text: providesKey(org)
        ? "Filled in from your organisation, which hands out a key: save, and sessions use it unless you paste your own."
        : "Filled in from your organisation. It does not hand out keys — paste your own, then save.",
    });
  };

  const types = providerTypes(saved);
  const type = types.find((t) => t.name === form.provider);
  const keyless = type?.key === "none";
  const keyState = saved.api_key_set ? (KEY_SOURCES[saved.api_key_source ?? "file"] ?? "Key saved") : null;

  return (
    <section className="group">
      <h3>Models</h3>

      <dl className="facts wide">
        <dt>Settings file</dt>
        <dd className="mono micro">
          {saved.path}
          {!saved.exists && <span className="muted"> — not written yet; saving creates it</span>}
        </dd>
      </dl>

      {/* The same colour as a read-only session, because it is the same situation:
          what is on screen is real, and editing it will not change what happens. */}
      {saved.overrides.map((o) => (
        <div key={`${o.source}:${o.detail}`} className="banner readonly">
          <p>{describeOverride(o)}</p>
        </div>
      ))}

      <form
        className="stack measure"
        style={{ gap: "var(--space-3)", marginTop: "var(--space-3)" }}
        onSubmit={(e) => {
          e.preventDefault();
          void save();
        }}
      >
        <label>
          Provider
          <select value={form.provider} onChange={(e) => edit({ provider: e.target.value })} aria-label="Provider">
            {types.map((t) => (
              <option key={t.name} value={t.name}>
                {t.label}
              </option>
            ))}
            {/* A provider this window has no name for — set by hand, or by a newer
                daemon — is shown as itself rather than silently replaced. */}
            {!type && <option value={form.provider}>{form.provider}</option>}
          </select>
          {type && <span className="note">{type.summary}</span>}
        </label>

        <label>
          Address <small>{addressHint(type)}</small>
          <input
            value={form.baseUrl}
            onChange={(e) => edit({ baseUrl: e.target.value })}
            placeholder={type?.url_example ?? type?.default_url ?? "https://…"}
            spellCheck={false}
            inputMode="url"
            aria-label="Address"
            aria-required={type?.url === "required" ? true : undefined}
          />
        </label>

        {/* A provider that takes no key is asked for none. */}
        {keyless ? (
          <p className="note">{type?.label ?? form.provider} takes no key.</p>
        ) : (
          <label>
            API key{" "}
            <small>
              {keyState
                ? saved.api_key_source === "organisation"
                  ? "your organisation's; one you paste wins over it"
                  : "leave empty to keep the one that is saved"
                : "none is saved — sessions cannot reach a model without one"}
            </small>
            <input
              type="password"
              value={form.apiKey}
              onChange={(e) => edit({ apiKey: e.target.value })}
              // Never dots: a row of them reads as the key being shown back, which it is not.
              placeholder={keyState ? "Paste a new key to replace the saved one" : "Paste your key"}
              autoComplete="off"
              spellCheck={false}
              aria-label="API key"
            />
          </label>
        )}
        {!keyless && <KeyHelp org={org} saved={saved} />}
        <div className="inline-form" style={{ marginBottom: 0, alignItems: "center" }}>
          {keyState ? <Pill status="allowed">{keyState}</Pill> : !keyless && <Pill status="offline">No key</Pill>}
          {/* Only a key in the file can be removed from here. One from the environment
              or from OpenCode is somebody else's to take away. */}
          {saved.api_key_set && saved.api_key_source === "file" && (
            <button type="button" className="link" onClick={() => void removeKey()} disabled={busy !== null}>
              {busy === "removing" ? "Removing…" : "Remove saved key"}
            </button>
          )}
        </div>

        <details className="advanced">
          <summary className="note">Advanced</summary>
          <label style={{ marginTop: "var(--space-2)" }}>
            How the key is sent <small>most providers take the first; a gateway often wants the second</small>
            <select value={form.auth} onChange={(e) => edit({ auth: e.target.value as ModelForm["auth"] })}>
              <option value="api_key">As an x-api-key header</option>
              <option value="bearer">As Authorization: Bearer</option>
            </select>
          </label>
        </details>

        <div className="inline-form" style={{ marginBottom: 0 }}>
          <button type="button" onClick={() => void discover()} disabled={busy !== null}>
            {busy === "discovering" ? "Asking…" : "Discover models"}
          </button>
          {discovery && discovery.failures.length === 0 && (
            <span className="note">
              {discovery.models.length === 0 ? "The provider answered, and offers nothing." : `${discovery.models.length} offered.`}
            </span>
          )}
        </div>
        {discovery?.failures.map((f) => (
          <p key={f.provider} className="note error">
            {f.provider} refused: {f.reason}
          </p>
        ))}

        {/* One list for all three roles. It suggests; it does not restrict, because a
            gateway can serve a model it does not list. */}
        <datalist id="troupe-models">
          {[...offered.values()].map((m) => (
            <option key={m.id} value={m.id} />
          ))}
        </datalist>
        {MODEL_ROLES.map((role) => {
          const picked = offered.get(form.models[role].trim());
          const detail = picked ? describeOffer(picked) : "";
          return (
            <label key={role}>
              {ROLES[role].label} <small>{ROLES[role].hint}</small>
              <input
                value={form.models[role]}
                onChange={(e) => editRole(role, e.target.value)}
                list="troupe-models"
                placeholder={discovery ? "Pick one, or type an id" : "Type an id, or discover what is offered"}
                spellCheck={false}
                className="mono"
              />
              {detail && <span className="note">{detail}</span>}
            </label>
          );
        })}

        <Failed error={error} />
        {outcome && (
          <p className="note">
            {outcome.done && <Pill status="allowed">Saved</Pill>} {outcome.text}
          </p>
        )}

        <div className="inline-form" style={{ marginBottom: 0 }}>
          <button
            type="submit"
            className="primary"
            disabled={busy !== null || !form.provider || (type?.url === "required" && form.baseUrl.trim() === "")}
          >
            {busy === "saving" ? "Saving…" : "Save"}
          </button>
          {org?.configured && (
            <button type="button" onClick={useOrg} disabled={busy !== null}>
              Use organisation defaults
            </button>
          )}
        </div>
      </form>
    </section>
  );
}
