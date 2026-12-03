// Integrations: what this plane talks to that is not a person.
//
// First the plane's GitHub App, the one identity its pods clone and push with: what is set
// (never the key: its fingerprint and which transit version it is), a test against GitHub
// that writes nothing, and, for a platform admin, setting it and removing it. A change is
// previewed with the audit's own fields and confirmed; removing it is typed by its App ID.
// The private key and the webhook secret are pasted once and imported into OpenBao by the
// plane; nothing here keeps them, and no answer ever carries them back. A platform admin
// also sees what the App's webhook took lately and what the plane did with each delivery.
// On a `gitops` plane the App's ID, API URL and installations come from a `GitHubApp`
// resource: shown locked, with where they come from, and only its key and webhook secret,
// which no repository holds, are set here.
//
// Then the key the plane signs what it tells people's machines with (#657): its fingerprint,
// which a person compares with what their machine pinned at sign-in, when it was made, and
// every version. A platform admin rotates it, typed by the current fingerprint: every machine
// that pinned the old one then asks its person to accept the new one.
//
// Then the releases kept in the plane's object store, which machines update from with no way
// to GitHub: each version mirrored, and one being copied. A platform admin mirrors a release
// by its version; the plane checks its manifest against the release keys before it copies
// anything, and a manifest they did not sign is refused with the plane's sentence.
//
// Then three lists `admin.integrations.list` answers, read-only on purpose: the MCP servers
// more than one profile carries (the organisation's, and the blast radius of retiring one),
// every host anything dials against the same policy the pods' NetworkPolicy is made from,
// with where it was declared, which is where it is changed, and every trigger's
// notification target checked again rather than trusted.
//
// Last the webhook notification channels the plane posts people's notifications to
// (`NotificationChannels`, troupe #1346).

import { useState } from "react";
import type { JSX } from "react";
import type { GitHubApp, GitHubAppChange, GitHubCheck, GitHubDelivery, GitHubRepositoryTest, IntegrationServer, Integrations as IntegrationsAnswer, PlaneReleases, SigningKey } from "@troupe/client";
import { describeError, show, useConsole, useLoad } from "../console";
import { NotificationChannels } from "./NotificationChannels";
import { AuditNote, Checks, Empty, Field, Fields, GitopsProblem, Loaded, Locked, Preview, Region, Status, changed, useChange, when } from "./bits";
import type { DiffLine } from "./bits";

export function Integrations(): JSX.Element {
  const { admin } = useConsole();
  const [load, reload] = useLoad(() => Promise.all([admin.github(), admin.integrations()]), [admin]);
  return (
    <div className="page">
      <p className="lead">What this plane talks to that is not a person, and whether the cluster's policy lets it.</p>
      <Loaded load={load} what="the integrations" retry={reload}>
        {([app, answer]) => (
          <>
            <GitHubCard app={app} onApplied={reload} />
            <Deliveries />
            <SigningCard />
            <ReleasesCard />
            <Servers answer={answer} />
            <Egress answer={answer} />
            <Notify answer={answer} />
            <NotificationChannels />
          </>
        )}
      </Loaded>
    </div>
  );
}

// -- the GitHub App --------------------------------------------------------------------

interface AppForm {
  appId: string;
  apiUrl: string;
  installations: string;
  privateKey: string;
  webhookSecret: string;
}

function formOf(app: GitHubApp): AppForm {
  return {
    appId: app.app_id === null ? "" : String(app.app_id),
    apiUrl: app.api_url === "https://api.github.com" ? "" : app.api_url,
    installations: app.installations.map((i) => `${i.owner} ${i.installation_id}`).join("\n"),
    privateKey: "",
    webhookSecret: "",
  };
}

/** The installations as the form holds them, one `owner id` a line; null where one does not read. */
function installationsOf(text: string): Array<{ owner: string; installation_id: number }> | null {
  const lines = text.split("\n").map((l) => l.trim()).filter(Boolean);
  const read = lines.map((l) => {
    const [owner, id, ...rest] = l.split(/[\s,]+/);
    return owner && id && /^\d+$/.test(id) && rest.length === 0 ? { owner, installation_id: Number(id) } : null;
  });
  return read.every((r) => r !== null) ? (read as Array<{ owner: string; installation_id: number }>) : null;
}

/**
 * What the form asks for, as `admin.github.put` takes it: only the keys that moved. On a
 * gitops plane only the key and the webhook secret, which no resource holds.
 */
function changeOf(app: GitHubApp, form: AppForm): GitHubAppChange | null {
  const change: GitHubAppChange = {};
  if (app.gitops) {
    if (form.privateKey.trim() !== "") change.private_key = form.privateKey.trim();
    if (form.webhookSecret.trim() !== "") change.webhook_secret = form.webhookSecret.trim();
    return change;
  }
  const installations = installationsOf(form.installations);
  if (installations === null) return null;
  const id = form.appId.trim() === "" ? null : /^\d+$/.test(form.appId.trim()) ? Number(form.appId.trim()) : NaN;
  if (Number.isNaN(id)) return null;
  if (id !== app.app_id) change.app_id = id;
  const api = form.apiUrl.trim() === "" ? null : form.apiUrl.trim();
  if ((api ?? "https://api.github.com") !== app.api_url) change.api_url = api;
  if (JSON.stringify(installations) !== JSON.stringify(app.installations)) change.installations = installations;
  if (form.privateKey.trim() !== "") change.private_key = form.privateKey.trim();
  if (form.webhookSecret.trim() !== "") change.webhook_secret = form.webhookSecret.trim();
  return change;
}

// What the fix loop needs first, then whatever else the installation was given there.
const FIRST_PERMISSIONS = ["contents", "pull_requests", "checks"];
const PERMISSION_WORDS: Record<string, string> = { contents: "Contents", pull_requests: "Pull requests", checks: "Checks" };

/**
 * What an installation token minted for one repository could do there, as GitHub granted it.
 * The token itself was revoked by the plane and is in no answer: nothing of it is shown.
 */
function TokenPermissions({ test }: { test: GitHubRepositoryTest }): JSX.Element {
  const keys = [...FIRST_PERMISSIONS, ...Object.keys(test.permissions).filter((k) => !FIRST_PERMISSIONS.includes(k)).sort()];
  return (
    <div aria-label={`What a token for ${test.name} can do`}>
      <p className="note">
        A token for <span className="mono">{test.name}</span> (installation {test.installation_id}) was minted
        {test.revoked ? " and revoked at once" : ", and GitHub did not confirm it revoked: it expires within the hour"}. It is never shown.
      </p>
      <div className="scroll">
        <table className="permissions">
          <thead>
            <tr>
              <th scope="col">Permission</th>
              <th scope="col">There</th>
            </tr>
          </thead>
          <tbody>
            {keys.map((k) => (
              <tr key={k}>
                <th scope="row">{PERMISSION_WORDS[k] ?? k.replace(/_/g, " ")}</th>
                <td>{test.permissions[k] ?? "none"}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
    </div>
  );
}

function GitHubCard({ app, onApplied }: { app: GitHubApp; onApplied: () => void }): JSX.Element {
  const { admin, role } = useConsole();
  const platform = role === "platform_admin";
  const { done, apply } = useChange(onApplied);
  const [form, setForm] = useState<AppForm | null>(null);
  const [previewing, setPreviewing] = useState(false);
  const [removing, setRemoving] = useState(false);
  const [check, setCheck] = useState<{ state: "asking" } | { state: "done"; answer: GitHubCheck } | { state: "failed"; error: unknown } | null>(null);
  const change = form ? changeOf(app, form) : null;
  const lines: DiffLine[] = change
    ? [
        ...changed({ app_id: app.app_id, api_url: app.api_url, installations: app.installations }, {
          app_id: "app_id" in change ? change.app_id : app.app_id,
          api_url: "api_url" in change ? (change.api_url ?? "https://api.github.com") : app.api_url,
          installations: change.installations ?? app.installations,
        }),
        ...(change.private_key ? [{ field: "private_key", from: app.private_key.fingerprint ?? null, to: "the key pasted, by its fingerprint once imported" }] : []),
        ...(change.webhook_secret ? [{ field: "webhook_secret", from: app.webhook?.secret.set ? `version ${String(app.webhook.secret.version)}` : null, to: "the secret typed, never shown" }] : []),
      ]
    : [];
  const busy = form !== null || removing;
  // On a gitops plane the App's ID, API URL and installations are a `GitHubApp` resource's.
  const locked = Boolean(app.gitops);

  const [repository, setRepository] = useState("");
  const test = () => {
    setCheck({ state: "asking" });
    admin.checkGithub(repository.trim() || undefined).then(
      (answer) => setCheck({ state: "done", answer }),
      (error: unknown) => setCheck({ state: "failed", error }),
    );
  };

  return (
    <section className="card" aria-label="The GitHub App">
      <header>
        <h2>The GitHub App</h2>
        <span className="meta">
          {app.configured ? (
            <Status kind="running" glyph="●">
              configured
            </Status>
          ) : (
            <Status kind="muted" glyph="○">
              not configured
            </Status>
          )}
        </span>
      </header>
      <p>The one identity this plane's pods clone and push with, on the repositories the organisation installed it on. Its key is in OpenBao's transit engine, where nothing can take a copy.</p>
      {app.gitops && (
        <Locked things="GitHub App's ID, API URL and installations, and every team's GitHub repositories," source={app.gitops.source}>
          <p className="note">
            They come from the resource <code>GitHubApp/{app.gitops.resource}</code>
            {app.gitops.generation !== null ? `, read at generation ${app.gitops.generation}` : ""}. The App's private key and webhook secret are no resource's: they are still set here, into OpenBao.
          </p>
          <GitopsProblem gitops={app.gitops} />
        </Locked>
      )}
      {done && <AuditNote action={done.action} subject={done.subject} detail={done.detail} />}
      <Fields
        rows={[
          ["App ID", show(app.app_id)],
          ["API", <span className="mono">{app.api_url}</span>],
          ["Clones from", <span className="mono">{app.git_url ?? "—"}</span>],
          ["Installations", app.installations.length ? app.installations.map((i) => `${i.owner} (${i.installation_id})`).join(", ") : "none"],
          [
            "Private key",
            app.private_key.set ? (
              <>
                <span className="mono">{app.private_key.fingerprint}</span>
                <span className="hint">
                  {" "}
                  {app.private_key.type}, transit key {app.private_key.transit_key} version {app.private_key.version}; never shown
                </span>
              </>
            ) : (
              "not set"
            ),
          ],
          [
            "Webhook",
            app.webhook ? (
              <>
                <span className="mono">{app.webhook.path}</span>
                <span className="hint">
                  {" "}
                  {app.webhook.secret.set ? `signed with a secret at version ${String(app.webhook.secret.version)}; never shown` : "no secret set, so every delivery is refused"}
                </span>
              </>
            ) : (
              "—"
            ),
          ],
          ["A session's clone token", Object.entries(app.permissions).map(([k, v]) => `${k}: ${v}`).join(", ") || "—"],
          ["Changed", app.updated_by ? `${when(app.updated_at)} by ${app.updated_by}` : "—"],
        ]}
      />
      {platform && !busy && (
        <div className="actions">
          <label className="inline">
            Repository <span className="hint">optional: owner/name, to see what a token there can do</span>
            <input
              value={repository}
              onChange={(e) => setRepository(e.target.value)}
              placeholder="acme/widgets"
              spellCheck={false}
              aria-label="Repository to test"
              className="mono"
            />
          </label>
          <button type="button" onClick={test} disabled={check?.state === "asking"}>
            {check?.state === "asking" ? "Asking GitHub…" : "Test it"}
          </button>
          <button type="button" onClick={() => setForm(formOf(app))}>
            {locked ? "Set its key or webhook secret" : app.app_id === null ? "Set the App" : "Change the App"}
          </button>
          {app.app_id !== null && (!locked || app.gitops?.problem === "missing") && (
            <button type="button" className="danger" onClick={() => setRemoving(true)}>
              Remove the App
            </button>
          )}
        </div>
      )}
      {!platform && <p className="note">Only a platform admin changes or tests the App: one App serves every team on the plane.</p>}
      {check?.state === "done" && (
        <div className="check" role="status" aria-label="What GitHub said">
          <p>{check.answer.ok ? `GitHub knows the App${check.answer.app?.slug ? ` as ${check.answer.app.slug}` : ""}, and every installation set here.` : "The App does not work as set:"}</p>
          <Checks checks={check.answer.checks} />
          {check.answer.repository && <TokenPermissions test={check.answer.repository} />}
        </div>
      )}
      {check?.state === "failed" && (
        <p className="field-error" role="alert">
          {describeError(check.error)}
        </p>
      )}
      {form && !previewing && (
        <form
          className="edit grid"
          aria-label="The GitHub App"
          onSubmit={(e) => {
            e.preventDefault();
            setPreviewing(true);
          }}
        >
          {!locked && (
            <>
              <Field label="App ID" hint="The number on the App's settings page at GitHub.">
                {(p) => <input {...p} value={form.appId} onChange={(e) => setForm({ ...form, appId: e.target.value })} inputMode="numeric" autoComplete="off" />}
              </Field>
              <Field label="API URL" hint="Empty for github.com. https://api.<name>.ghe.com for Enterprise Cloud; https://<host>/api/v3 for Enterprise Server.">
                {(p) => <input {...p} value={form.apiUrl} onChange={(e) => setForm({ ...form, apiUrl: e.target.value })} placeholder="https://api.github.com" spellCheck={false} />}
              </Field>
              <Field
                label="Installations"
                hint="One a line: the organisation or account, then the installation's number from its URL at GitHub. The whole list: one left out is no longer used."
                error={installationsOf(form.installations) === null ? "Each line is an owner and a number, like example-org 77001." : null}
              >
                {(p) => <textarea {...p} value={form.installations} onChange={(e) => setForm({ ...form, installations: e.target.value })} rows={3} spellCheck={false} />}
              </Field>
            </>
          )}
          <Field
            label="Private key"
            hint={
              app.private_key.set
                ? "Empty keeps the key there is. A new PEM becomes its next version, and the plane signs with it from then on."
                : "The PEM GitHub downloads. The plane imports it into OpenBao and keeps no copy; it is in no answer afterwards."
            }
          >
            {(p) => (
              <textarea
                {...p}
                value={form.privateKey}
                onChange={(e) => setForm({ ...form, privateKey: e.target.value })}
                rows={4}
                spellCheck={false}
                autoComplete="off"
                placeholder="-----BEGIN RSA PRIVATE KEY-----"
              />
            )}
          </Field>
          <Field
            label="Webhook secret"
            hint={
              app.webhook?.secret.set
                ? "Empty keeps the secret there is. A new one must be typed into the App's webhook settings at GitHub too."
                : "As typed into the App's webhook settings at GitHub, at least 32 characters (openssl rand -hex 32 makes one). Kept in OpenBao, never shown back."
            }
          >
            {(p) => <input {...p} type="password" value={form.webhookSecret} onChange={(e) => setForm({ ...form, webhookSecret: e.target.value })} autoComplete="off" spellCheck={false} />}
          </Field>
          <div className="actions">
            <button type="submit" className="primary" disabled={!change || lines.length === 0}>
              Preview
            </button>
            <button type="button" onClick={() => setForm(null)}>
              Cancel
            </button>
          </div>
        </form>
      )}
      {form && previewing && change && (
        <Preview
          title="github/app"
          lines={lines}
          effects={appWords(app, change)}
          verb="Apply"
          onCancel={() => setPreviewing(false)}
          cancel="Back to editing"
          onConfirm={async () => {
            await apply("github.put", "app", () => admin.putGithub(change), "The GitHub App is changed.", (a) => (a as GitHubApp).changes);
            setPreviewing(false);
            setForm(null);
          }}
        />
      )}
      {removing && app.app_id !== null && (
        <Preview
          title="github/app"
          lines={[
            { field: "app_id", from: app.app_id, to: null },
            { field: "installations", from: app.installations.map((i) => i.owner), to: [] },
            { field: "fingerprint", from: app.private_key.fingerprint, to: null },
          ]}
          effects={[
            "A session that names a repository is refused from now on, and a pod asking for a session's token is given none.",
            "Sessions already cloned keep what they cloned; their next push or pull request has no token.",
            "The key stays in OpenBao, where nothing signs with it. Setting an App again with a key imports that as its next version.",
          ]}
          verb="Remove the App"
          typeToConfirm={String(app.app_id)}
          onCancel={() => setRemoving(false)}
          onConfirm={async () => {
            await apply("github.delete", "app", () => admin.deleteGithub(app.app_id!), "The GitHub App is removed.", (a) => (a as GitHubApp).changes);
            setRemoving(false);
          }}
        />
      )}
    </section>
  );
}

function appWords(app: GitHubApp, change: GitHubAppChange): string[] {
  const out: string[] = [];
  if ("app_id" in change) out.push(change.app_id === null ? "The plane has no App ID: no session can name a repository." : `The plane signs as App ${change.app_id}.`);
  if (change.private_key) out.push(app.private_key.set ? "The key becomes the next version in OpenBao and the plane signs with it; GitHub must hold its public half." : "The key is imported into OpenBao and is in no answer afterwards.");
  if (change.installations) {
    const owners = change.installations.map((i) => i.owner);
    const gone = app.installations.filter((i) => !owners.includes(i.owner)).map((i) => i.owner);
    if (gone.length) out.push(`A session can no longer name a repository of ${gone.join(", ")}.`);
    out.push(owners.length ? `Sessions may name repositories of ${owners.join(", ")}.` : "No installation is left: no session can name a repository.");
  }
  if (change.webhook_secret) out.push("Every delivery is checked against the new secret from now on: GitHub's webhook settings must have the same one, or its deliveries are refused.");
  if ("api_url" in change) out.push(`Clones come from where ${change.api_url ?? "https://api.github.com"} says, and each profile must declare that host in egress.gitHosts.`);
  out.push("Test it afterwards: the test asks GitHub with the App's own key.");
  return out;
}

// -- the plane's signing key ------------------------------------------------------------

function SigningCard(): JSX.Element {
  const { admin, role } = useConsole();
  const platform = role === "platform_admin";
  const [load, reload] = useLoad(() => admin.signing(), [admin]);
  const { done, apply } = useChange(reload);
  const [rotating, setRotating] = useState(false);

  return (
    <section className="card" aria-label="The plane's signing key">
      <header>
        <h2>The plane's signing key</h2>
      </header>
      <p>
        What this plane tells people's machines, the versions it serves and the organisation's defaults and limits, it signs with this key. Each machine pins it
        when its person signs in, and takes nothing it did not sign. It is in OpenBao's transit engine, where nothing can take a copy, and it is not the
        release key.
      </p>
      {done && <AuditNote action={done.action} subject={done.subject} detail={done.detail} />}
      <Loaded load={load} what="the signing key" retry={reload}>
        {(key: SigningKey) => (
          <>
            <Fields
              rows={[
                ["Fingerprint", <span className="mono">{key.fingerprint}</span>],
                ["Algorithm", key.algorithm],
                ["Made", key.created_at ? when(key.created_at) : "—"],
                ["Version", String(key.version)],
                ["Public key", <span className="mono">{key.public_key}</span>],
              ]}
            />
            {key.versions.length > 1 && (
              <p className="note">
                Earlier versions, which sign nothing any more:{" "}
                {key.versions
                  .filter((v) => v.version !== key.version)
                  .map((v) => `${v.version} (${v.fingerprint})`)
                  .join(", ")}
                .
              </p>
            )}
            <p className="note">A person whose machine says this plane's key has changed checks the fingerprint it shows against the one here before accepting it.</p>
            {platform && !rotating && (
              <div className="actions">
                <button type="button" className="danger" onClick={() => setRotating(true)}>
                  Rotate the key
                </button>
              </div>
            )}
            {!platform && <p className="note">Only a platform admin rotates the key: every machine signed in to the plane is asked to accept the new one.</p>}
            {rotating && (
              <Preview
                title="signing/key"
                lines={[
                  { field: "fingerprint", from: key.fingerprint, to: "a new key's, made by OpenBao" },
                  { field: "version", from: key.version, to: key.version + 1 },
                ]}
                effects={[
                  "The new key signs everything from now on; the old one signs nothing again.",
                  "Every machine that pinned the old key refuses what the new one signs until its person accepts the new fingerprint, which they check here.",
                  "Until they do, those machines keep the organisation's document they have and update as if signed in nowhere.",
                ]}
                verb="Rotate the key"
                typeToConfirm={key.fingerprint}
                onCancel={() => setRotating(false)}
                onConfirm={async () => {
                  await apply("signing.rotate", "troupe-plane-signing", () => admin.rotateSigning(key.fingerprint), "The plane's signing key is rotated.", (a) => (a as SigningKey).changes);
                  setRotating(false);
                }}
              />
            )}
          </>
        )}
      </Loaded>
    </section>
  );
}

// -- the releases kept here ---------------------------------------------------------------

function ReleasesCard(): JSX.Element {
  const { admin, role } = useConsole();
  const platform = role === "platform_admin";
  const [load, reload] = useLoad(() => admin.releases(), [admin]);
  const { done, apply } = useChange(reload);
  const [version, setVersion] = useState("");
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);

  const mirror = async (): Promise<void> => {
    const wanted = version.trim().replace(/^v/, "");
    if (!wanted) return;
    setBusy(true);
    setError(null);
    try {
      await apply(
        "release.mirror",
        `v${wanted}`,
        () => admin.mirrorRelease(wanted),
        `Release ${wanted} is being copied. It is listed as mirrored once its manifest is written, last.`,
      );
      setVersion("");
    } catch (e) {
      setError(describeError(e));
    } finally {
      setBusy(false);
    }
  };

  return (
    <section className="card" aria-label="Releases kept on this plane">
      <header>
        <h2>Releases kept on this plane</h2>
      </header>
      <p>
        People's machines update from here, with no way to GitHub, once <em>Where people's machines get releases</em> on the Policy page names this plane's{" "}
        <code>/downloads</code>. A release is copied with its signed manifest, which the plane checks against the release keys before it copies anything; every
        machine checks each file against the release key again before it installs it.
      </p>
      {done && <AuditNote action={done.action} subject={done.subject} detail={done.detail} />}
      <Loaded load={load} what="the releases kept here" retry={reload}>
        {(answer: PlaneReleases) => (
          <>
            <Fields
              rows={[
                ["Copied from", <span className="mono">{answer.source}</span>],
                ["Machines get releases from", answer.release_url ? <span className="mono">{answer.release_url}</span> : "GitHub's release pages (the setting is empty)"],
              ]}
            />
            {answer.releases.length === 0 ? (
              <Empty title="No release kept here">No release is in this plane's object store yet.</Empty>
            ) : (
              <div className="scroll">
                <table>
                  <thead>
                    <tr>
                      <th>Version</th>
                      <th>State</th>
                      <th>Files</th>
                    </tr>
                  </thead>
                  <tbody>
                    {answer.releases.map((r) => (
                      <tr key={r.version}>
                        <td className="mono">{r.version}</td>
                        <td>{r.state === "mirrored" ? "Mirrored" : "Being copied"}</td>
                        <td>{r.files}</td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            )}
            {platform ? (
              <form
                className="actions"
                onSubmit={(e) => {
                  e.preventDefault();
                  void mirror();
                }}
              >
                <Field label="Release to mirror" hint="Its version, as it is numbered: 0.24.0-beta." error={error}>
                  {(props) => <input {...props} value={version} onChange={(e) => setVersion(e.target.value)} placeholder="0.24.0-beta" />}
                </Field>
                <button type="submit" disabled={busy || version.trim() === ""}>
                  Mirror the release
                </button>
              </form>
            ) : (
              <p className="note">Only a platform admin mirrors a release: it is what every machine updating from this plane installs.</p>
            )}
          </>
        )}
      </Loaded>
    </section>
  );
}

// -- what the plane dials ---------------------------------------------------------------

function credential(s: IntegrationServer): string {
  if (s.credential_mode === "person") return `each person's own${s.credential_ref ? `, in slot ${s.credential_ref}` : ""}`;
  if (s.credential_mode === "client_credentials") return "each profile's own identity, by client credentials";
  if (s.credential_ref) return `a Secret named ${s.credential_ref}`;
  return "none";
}

function Servers({ answer }: { answer: IntegrationsAnswer }): JSX.Element {
  return (
    <>
      <Region>MCP servers · more than one profile</Region>
      <p className="note">An organisation's integration rather than one profile's: the profiles are the blast radius of retiring it.</p>
      {answer.servers.length === 0 ? <Empty title="No shared server">No server is carried by two profiles: everything below belongs to one.</Empty> : <ServerTable servers={answer.servers} />}
      {answer.profile_servers.length > 0 && (
        <>
          <Region>MCP servers · one profile each</Region>
          <ServerTable servers={answer.profile_servers} />
        </>
      )}
    </>
  );
}

function ServerTable({ servers }: { servers: IntegrationServer[] }): JSX.Element {
  return (
    <div className="scroll">
      <table>
        <thead>
          <tr>
            <th>Server</th>
            <th>URL</th>
            <th>Credential</th>
            <th>Carried by</th>
          </tr>
        </thead>
        <tbody>
          {servers.map((s) => (
            <tr key={s.name}>
              <td>{s.name}</td>
              <td className="mono">{s.url}</td>
              <td>{credential(s)}</td>
              <td>{s.profiles.join(", ")}</td>
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
}

function Egress({ answer }: { answer: IntegrationsAnswer }): JSX.Element {
  return (
    <>
      <Region>Every host anything here dials</Region>
      <p className="note">
        Checked against the same function the pods' network policy is made from. A host the policy refuses is a tool that fails the first time somebody uses it,
        and it is changed where it was declared, which is the column beside it. Read-only here: an allowlist edited in two places is one nobody trusts.
      </p>
      {answer.egress.length === 0 ? (
        <Empty title="Nothing dials out">Nothing here dials anything outside the plane.</Empty>
      ) : (
        <div className="scroll">
          <table>
            <thead>
              <tr>
                <th>Host</th>
                <th>Declared by</th>
                <th>The policy</th>
              </tr>
            </thead>
            <tbody>
              {answer.egress.map((e) => (
                <tr key={e.host}>
                  <td className="mono">{e.host}</td>
                  <td>{e.from}</td>
                  <td>
                    {e.allowed ? (
                      <Status kind="running" glyph="●">
                        allowed
                      </Status>
                    ) : (
                      <Status kind="denied" glyph="✕">
                        refused
                      </Status>
                    )}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
    </>
  );
}

function Notify({ answer }: { answer: IntegrationsAnswer }): JSX.Element {
  return (
    <>
      <Region>Where outcomes are sent</Region>
      <p className="note">
        A trigger may post its outcome somewhere. The target must name a host and must not be this machine; it is checked again here rather than trusted, since one that
        passed when it was saved and does not now is what somebody needs told.
      </p>
      {answer.notify.length === 0 ? (
        <Empty title="No notification target">No trigger sends its outcome anywhere.</Empty>
      ) : (
        <ul className="plain">
          {answer.notify.map((n) => (
            <li key={`${n.team}/${n.trigger}`}>
              {n.refusal ? (
                <Status kind="denied" glyph="✕">
                  would be refused
                </Status>
              ) : (
                <Status kind="running" glyph="●">
                  passes
                </Status>
              )}{" "}
              <span className="mono">
                {n.team}/{n.trigger}
              </span>{" "}
              <span className="mono">{n.url}</span>
              {n.refusal && <span> · {n.refusal}</span>}
            </li>
          ))}
        </ul>
      )}
    </>
  );
}

/**
 * What the plane did with a delivery, as a sentence: the runs it fired, the session it sent
 * back to work, or why it did neither. The plane's record keys each of these by a field
 * (`fired`, `resumed`, `ignored`, `failed`, `ping`); the reader is told what happened, not
 * which field said so.
 */
export function outcomeWords(outcome: Record<string, unknown>): string {
  const text = (v: unknown): string => (typeof v === "string" ? v : show(v));
  const end = (s: string): string => (/[.!?]$/.test(s) ? s : `${s}.`);
  if (outcome["ping"]) return "GitHub checked that the webhook answers.";
  if (typeof outcome["resumed"] === "string") return `Sent ${outcome["resumed"]} back to work.`;
  if (outcome["ignored"] !== undefined) return end(`Nothing done: ${text(outcome["ignored"])}`);
  if (outcome["failed"] !== undefined) return end(`Failed: ${text(outcome["failed"])}`);
  if (Array.isArray(outcome["fired"])) {
    const each = (outcome["fired"] as Array<Record<string, unknown>>).map((f) => {
      const trigger = text(f["trigger"]);
      if (f["refused"] !== undefined) return `${trigger} was refused: ${text(f["refused"])}`;
      if (f["skipped"] !== undefined) return `${trigger}'s run ${text(f["run"])} was skipped: ${text(f["skipped"])}`;
      return `fired ${trigger}, run ${text(f["run"])}`;
    });
    const said = each.join("; ");
    if (!said) return "Nothing fired.";
    return end(said.charAt(0).toUpperCase() + said.slice(1));
  }
  const rest = Object.values(outcome).map(text).join("; ");
  return rest ? end(rest.charAt(0).toUpperCase() + rest.slice(1)) : "—";
}

/** What the App's webhook took lately, and what the plane made of each: a platform admin's. */
function Deliveries(): JSX.Element | null {
  const { admin, role } = useConsole();
  const [load, reload] = useLoad(() => (role === "platform_admin" ? admin.githubDeliveries(20) : Promise.resolve(null)), [admin, role]);
  if (role !== "platform_admin") return null;
  return (
    <section aria-label="What GitHub has sent">
      <Region>What GitHub has sent</Region>
      <p className="note">
        The newest deliveries the App's webhook took, by GitHub's own id, and what the plane did with each: the runs it fired, the session it sent back to work, or
        why neither. Never what an issue or a review said.
      </p>
      <Loaded load={load} what="the deliveries" retry={reload}>
        {(deliveries: GitHubDelivery[] | null) =>
          !deliveries || deliveries.length === 0 ? (
            <Empty title="Nothing received yet">GitHub has sent this plane no delivery it took.</Empty>
          ) : (
            <div className="scroll">
              <table>
                <thead>
                  <tr>
                    <th>Received</th>
                    <th>Event</th>
                    <th>What the plane did</th>
                    <th>Delivery</th>
                  </tr>
                </thead>
                <tbody>
                  {deliveries.map((d) => (
                    <tr key={d.id}>
                      <td>{when(d.received_at)}</td>
                      <td className="mono">
                        {d.event}
                        {d.action ? `.${d.action}` : ""}
                      </td>
                      <td>{d.outcome ? outcomeWords(d.outcome) : "—"}</td>
                      <td className="mono">{d.id}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )
        }
      </Loaded>
    </section>
  );
}