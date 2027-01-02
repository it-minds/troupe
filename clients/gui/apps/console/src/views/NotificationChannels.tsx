// Notification channels (troupe #1346): the webhook channels this plane posts people's
// notifications to, a part of Integrations.
//
// Each channel is a URL a chat tool gave (Teams Workflows, Slack, Rocket.Chat) or a relay's,
// and the shape it posts in: a preset, or a template of its own copied from one and edited.
// The list says each one's scope (the organisation's, or a team's), the URL's host and never
// the rest of it (the URL is itself the credential that posts to the channel), whether a
// person who chose nothing is told on it, its signing key's version, and whether it is gone:
// a URL that answered 404 or 410 to every attempt, which a new URL clears.
//
// Making one: the form, a preview of the template filled with a sample event before it is
// saved (a template that breaks the rule is refused with the line that says where), then the
// change previewed and confirmed. A new channel comes back with its signing key, shown once,
// as a trigger's is. A channel is tested by posting the sample to its URL once; its key is
// rotated, previewed first, the new one shown once; removing one is typed by its name.
//
// On a gitops plane `NotificationChannel` resources hold the channels: the list is marked
// held in a repository, nothing is made or removed here, and the form takes only the URL,
// which no repository holds. The key is rotated here on either kind of plane.

import { useState } from "react";
import type { JSX } from "react";
import type { NotificationChannel, NotificationChannelChange, NotificationChannelPut, NotificationChannelTest, NotificationChannels as ChannelsAnswer, NotificationPreset } from "@troupe/client";
import { describeError, useConsole, useLoad } from "../console";
import { href } from "../route";
import { AuditNote, Empty, Field, Fields, Loaded, Locked, Preview, SecretOnce, Status, changed, linesOf, useChange, when } from "./bits";

/** What each preset is, in the list and the form. */
const PRESET_WORDS: Record<string, string> = {
  troupe: "Troupe's plain event, for a relay",
  slack: "Slack",
  teams: "Microsoft Teams (Workflows)",
  rocketchat: "Rocket.Chat",
};

interface Form {
  name: string;
  url: string;
  team: string;
  /** A preset's name, or `template` for one of its own. */
  shape: string;
  template: string;
  defaultOn: boolean;
  acceptsContent: boolean;
  acceptsSensitive: boolean;
  secret: string;
}

function formOf(c: NotificationChannel | null): Form {
  return {
    name: c?.name ?? "",
    url: "",
    team: c?.team ?? "",
    shape: c ? (c.preset ?? "template") : "teams",
    template: c?.template ?? "",
    defaultOn: c?.default_on ?? false,
    acceptsContent: c?.accepts_content ?? false,
    acceptsSensitive: c?.accepts_sensitive ?? false,
    secret: "",
  };
}

/** What the form asks for, as `admin.notification.channel.put` takes it: a new one whole, one that exists by what moved. */
function changeOf(c: NotificationChannel | null, f: Form, gitops: boolean): NotificationChannelChange {
  const url = f.url.trim();
  if (c && gitops) return { name: c.name, ...(url ? { url } : {}) };
  const shape = f.shape === "template" ? { preset: null, template: f.template } : { preset: f.shape, template: null };
  // The second mark is only with the first.
  const marks = { accepts_content: f.acceptsContent, accepts_sensitive: f.acceptsContent && f.acceptsSensitive };
  if (!c) return { name: f.name.trim(), url, team: f.team || null, ...shape, default_on: f.defaultOn, ...marks, ...(f.secret.trim() ? { secret: f.secret.trim() } : {}) };
  const change: NotificationChannelChange = { name: c.name };
  if (url) change.url = url;
  if (shape.preset !== c.preset || (shape.template ?? null) !== c.template) Object.assign(change, shape);
  if (f.defaultOn !== c.default_on) change.default_on = f.defaultOn;
  if (marks.accepts_content !== c.accepts_content || marks.accepts_sensitive !== c.accepts_sensitive) Object.assign(change, marks);
  return change;
}

export function NotificationChannels(): JSX.Element {
  const { admin, role, teams } = useConsole();
  const [load, reload] = useLoad(
    () => Promise.all([admin.notificationChannels(), admin.notificationPresets(), role === "platform_admin" ? admin.teams().then((ts) => ts.map((t) => t.name)) : Promise.resolve(teams)]),
    [admin, role, teams],
  );
  // The setting `chat_channels`: while it is off the plane posts to none of these and offers
  // them to nobody, and the page says so. A plane that cannot list its settings says nothing.
  const [settingsLoad] = useLoad(() => admin.settings().catch(() => null), [admin]);
  const chatOff = settingsLoad.state === "ready" && settingsLoad.data?.settings.find((s) => s.key === "chat_channels")?.value === false;
  return (
    <section className="card" aria-label="Notification channels">
      <header>
        <h2>Notification channels</h2>
      </header>
      <p>
        Where the plane posts people's notifications besides their app and browser: a chat channel in Teams, Slack or Rocket.Chat, or a relay. Each person chooses on their own
        Notifications page whether they are told on one; what is posted says what happened, never what a session said, but for a channel marked to accept content, which agents may also post their own text to.
      </p>
      {chatOff && (
        <p className="note chat-off">
          Nothing is posted to any channel here until Chat channels is on, on <a href={href({ page: "policy" })}>Policy and settings</a>, and people are offered none; a channel may be
          set up ahead, and the part people choose from is being redesigned. A channel marked to accept content takes what agents post either way.
        </p>
      )}
      <Loaded load={load} what="the notification channels" retry={reload}>
        {([answer, presets, mine]) => <Channels answer={answer} presets={presets.presets} teams={mine} onApplied={reload} />}
      </Loaded>
    </section>
  );
}

function Channels({ answer, presets, teams, onApplied }: { answer: ChannelsAnswer; presets: NotificationPreset[]; teams: string[]; onApplied: () => void }): JSX.Element {
  const { admin, role } = useConsole();
  const { done, apply } = useChange(onApplied);
  const gitops = answer.managed_by_gitops;
  const [editing, setEditing] = useState<{ channel: NotificationChannel | null } | null>(null);
  const [minted, setMinted] = useState<{ name: string; secret: string } | null>(null);
  const [asking, setAsking] = useState<{ kind: "rotate" | "delete"; channel: NotificationChannel } | null>(null);
  const [tests, setTests] = useState<Record<string, NotificationChannelTest | { failed: unknown } | "asking">>({});

  const test = (c: NotificationChannel) => {
    setTests({ ...tests, [c.name]: "asking" });
    admin.testNotificationChannel(c.name).then(
      (answer) => setTests((t) => ({ ...t, [c.name]: answer })),
      (failed: unknown) => setTests((t) => ({ ...t, [c.name]: { failed } })),
    );
  };

  // A test's answer is of the channel as it was: a change or a new key leaves it behind.
  const forget = (name: string) => setTests(({ [name]: _gone, ...rest }) => rest);

  const kept = (put: NotificationChannelPut) => {
    if (put.secret) setMinted({ name: put.channel.name, secret: put.secret });
  };

  return (
    <>
      {gitops && (
        <Locked things="notification channels" source={null}>
          <p className="note">A channel's URL and its signing key are no resource's: the URL is set here, with Change its URL, and the key with Rotate the key.</p>
        </Locked>
      )}
      {done && <AuditNote action={done.action} subject={done.subject} detail={done.detail} />}
      {minted && (
        <SecretOnce className="card key-once" title={`${minted.name}'s signing key`} secret={minted.secret} copy="Copy the key" onDone={() => setMinted(null)}>
          Every post to {minted.name} is signed with this key (Standard Webhooks: <code>webhook-signature</code> over <code>webhook-id.webhook-timestamp.body</code>). A chat tool ignores it;
          give it to a relay that checks it. Copy it now: it is not shown again, and losing it costs a rotation.
        </SecretOnce>
      )}
      {answer.channels.length === 0 ? (
        <Empty title="No notification channels yet">{gitops ? "A NotificationChannel resource in the repository makes one." : "Make one with the URL a chat tool gives you."}</Empty>
      ) : (
        <ul className="plain">
          {answer.channels.map((c) => {
            const t = tests[c.name];
            return (
              <li key={c.name} aria-label={`The channel ${c.name}`}>
                <h3>
                  {c.name}{" "}
                  {c.state === "gone" ? (
                    <Status kind="denied" glyph="✕">
                      Gone
                    </Status>
                  ) : !c.has_url ? (
                    <Status kind="muted" glyph="○">
                      no URL yet
                    </Status>
                  ) : (
                    <Status kind="running" glyph="●">
                      posting
                    </Status>
                  )}
                </h3>
                {c.state === "gone" && <p className="note">{c.gone_reason ?? "Its URL answered that it no longer exists"}, to every attempt of a delivery{c.gone_at ? ` (${when(c.gone_at)})` : ""}: nothing is posted to it until it is given a new URL.</p>}
                <Fields
                  rows={[
                    ["For", c.scope === "team" ? `the team ${c.team ?? ""}` : "the organisation"],
                    ["Posts to", <span className="mono">{c.host ?? "—"}</span>],
                    ["Shape", c.preset ? (PRESET_WORDS[c.preset] ?? c.preset) : "a template of its own"],
                    ["Someone who chose nothing", c.default_on ? "is told on it" : "is not told on it"],
                    ["Agents may post", c.accepts_content ? (c.accepts_sensitive ? "yes, sensitive sessions too" : "yes") : "no"],
                    ["Signing key", c.key.version !== null ? `version ${c.key.version}, set ${when(c.key.rotated_at)}${c.key.rotated_by ? ` by ${c.key.rotated_by}` : ""}; never shown` : "none"],
                  ]}
                />
                {!editing && !asking && (
                  <div className="actions">
                    <button type="button" onClick={() => test(c)} disabled={t === "asking" || c.state === "gone" || !c.has_url}>
                      {t === "asking" ? "Sending…" : "Send a test"}
                    </button>
                    <button type="button" onClick={() => {
                        forget(c.name);
                        setEditing({ channel: c });
                      }}>
                      {gitops ? "Change its URL" : "Change"}
                    </button>
                    <button type="button" onClick={() => {
                        forget(c.name);
                        setAsking({ kind: "rotate", channel: c });
                      }}>
                      Rotate the key
                    </button>
                    {!gitops && (
                      <button type="button" className="danger" onClick={() => setAsking({ kind: "delete", channel: c })}>
                        Remove
                      </button>
                    )}
                  </div>
                )}
                {t && t !== "asking" && <TestResult name={c.name} result={t} />}
                {asking?.channel.name === c.name && asking.kind === "rotate" && (
                  <Preview
                    title={c.name}
                    lines={[{ field: "signing key", from: `version ${c.key.version ?? 0}`, to: "a new key, shown once" }]}
                    effects={["The new key signs every post from the next one. A relay that checks the signature needs it; a chat tool does not.", "The old key stops signing at once."]}
                    verb="Rotate the key"
                    onCancel={() => setAsking(null)}
                    onConfirm={() =>
                      apply(
                        "notification.channel.key.rotate",
                        c.name,
                        () =>
                          admin.rotateNotificationChannelKey(c.name).then((put) => {
                            kept(put);
                            setAsking(null);
                            return put;
                          }),
                        `${c.name} has a new signing key.`,
                      )
                    }
                  />
                )}
                {asking?.channel.name === c.name && asking.kind === "delete" && (
                  <Preview
                    title={c.name}
                    lines={[{ field: "channel", from: c.name, to: null }]}
                    effects={["Nothing more is posted to it.", "Everybody's choices and handles for it go, and its signing key is deleted.", "What it was already sent stays in each person's record."]}
                    verb="Remove it"
                    typeToConfirm={c.name}
                    onCancel={() => setAsking(null)}
                    onConfirm={() => apply("notification.channel.delete", c.name, () => admin.deleteNotificationChannel(c.name).then(() => setAsking(null)), `${c.name} is removed.`)}
                  />
                )}
                {editing?.channel?.name === c.name && <ChannelForm channel={c} presets={presets} teams={teams} gitops={gitops} onDone={() => setEditing(null)} apply={apply} kept={kept} />}
              </li>
            );
          })}
        </ul>
      )}
      {!gitops && !editing && !asking && (
        <div className="actions">
          <button type="button" onClick={() => setEditing({ channel: null })} disabled={role !== "platform_admin" && teams.length === 0}>
            New channel
          </button>
        </div>
      )}
      {editing && editing.channel === null && <ChannelForm channel={null} presets={presets} teams={teams} gitops={gitops} onDone={() => setEditing(null)} apply={apply} kept={kept} />}
    </>
  );
}

function TestResult({ name, result }: { name: string; result: NotificationChannelTest | { failed: unknown } }): JSX.Element {
  if ("failed" in result) {
    return (
      <p className="field-error" role="alert">
        {describeError(result.failed)}
      </p>
    );
  }
  return (
    <div className="check" role="status" aria-label={`What ${name} answered`}>
      <p>{result.delivered ? `${name} took the sample, signed, naming you.` : `${name} did not take the sample: ${result.reason ?? "no reason given"}.`}</p>
      {result.preview && <pre className="mono manifest">{pretty(result.preview)}</pre>}
    </div>
  );
}

function pretty(body: string): string {
  try {
    return JSON.stringify(JSON.parse(body), null, 2);
  } catch {
    return body;
  }
}

type Apply = ReturnType<typeof useChange>["apply"];

function ChannelForm({
  channel,
  presets,
  teams,
  gitops,
  onDone,
  apply,
  kept,
}: {
  channel: NotificationChannel | null;
  presets: NotificationPreset[];
  teams: string[];
  gitops: boolean;
  onDone: () => void;
  apply: Apply;
  kept: (put: NotificationChannelPut) => void;
}): JSX.Element {
  const { admin, role } = useConsole();
  // A team admin's new channel is one of their teams'; a platform admin's starts as the organisation's.
  const [f, setF] = useState<Form>(() => ({ ...formOf(channel), ...(channel || role === "platform_admin" ? {} : { team: teams[0] ?? "" }) }));
  const [previewing, setPreviewing] = useState(false);
  const [sample, setSample] = useState<{ state: "asking" } | { state: "done"; body: string } | { state: "failed"; error: unknown } | null>(null);
  const set = (patch: Partial<Form>) => setF({ ...f, ...patch });
  const change = changeOf(channel, f, gitops);
  const named = channel?.name ?? (f.name.trim() || "the new channel");
  const before = channel ? { url: channel.host ? `${channel.host}/…` : null, preset: channel.preset, template: channel.template, default_on: channel.default_on, accepts_content: channel.accepts_content, accepts_sensitive: channel.accepts_sensitive } : {};
  const after = { ...before, ...(change.url ? { url: change.url } : {}), ...("preset" in change ? { preset: change.preset } : {}), ...("template" in change ? { template: change.template } : {}), ...(change.default_on !== undefined ? { default_on: change.default_on } : {}), ...(change.accepts_content !== undefined ? { accepts_content: change.accepts_content, accepts_sensitive: change.accepts_sensitive } : {}) };
  const lines = channel ? changed(before, after) : linesOf(Object.fromEntries(Object.entries(change).filter(([k, v]) => k !== "secret" && v !== null && v !== undefined).map(([k, v]) => [k, { from: null, to: v }])));
  const missing = !channel && (!f.name.trim() || !f.url.trim());
  const organisation = role === "platform_admin";

  const showSample = () => {
    setSample({ state: "asking" });
    admin.previewNotificationTemplate(f.shape === "template" ? { template: f.template } : { preset: f.shape }).then(
      (answer) => setSample({ state: "done", body: answer.preview ?? "" }),
      (error: unknown) => setSample({ state: "failed", error }),
    );
  };

  if (previewing) {
    return (
      <Preview
        title={named}
        lines={lines}
        effects={[
          ...(channel ? [] : ["The channel is made with a signing key, shown once, here.", "Nobody is told on it until they turn it on for themselves, unless it is on for everybody who has not chosen."]),
          ...(channel && change.url ? ["Every post goes to the new URL, checked again at each send; a channel that was gone posts again."] : []),
        ]}
        verb={channel ? "Save" : "Make it"}
        cancel="Back to editing"
        onCancel={() => setPreviewing(false)}
        onConfirm={() =>
          apply(
            "notification.channel.put",
            named,
            () =>
              admin.putNotificationChannel(change).then((put) => {
                kept(put);
                onDone();
                return put;
              }),
            channel ? `${named} is changed.` : `${named} is made.`,
            (answer) => (answer as NotificationChannelPut).changes,
          )
        }
      />
    );
  }

  return (
    <form
      className="edit grid"
      aria-label={channel ? `Change ${channel.name}` : "A new notification channel"}
      onSubmit={(e) => {
        e.preventDefault();
        setPreviewing(true);
      }}
    >
      {!channel && (
        <Field label="Name" hint="Lower-case letters, digits and hyphens, a letter first. What a person's choice names; it cannot change.">
          {(p) => <input {...p} value={f.name} onChange={(e) => set({ name: e.target.value })} spellCheck={false} autoComplete="off" />}
        </Field>
      )}
      <Field
        label="URL"
        hint={
          channel
            ? "Empty keeps the URL there is, which is not shown: it is the credential that posts to the channel. A new one clears Gone."
            : "The incoming webhook's URL, as the chat tool gave it. Listed by its host alone afterwards: it is the credential that posts to the channel."
        }
      >
        {(p) => <input {...p} type="password" value={f.url} onChange={(e) => set({ url: e.target.value })} spellCheck={false} autoComplete="off" />}
      </Field>
      {!channel && (
        <Field label="For" hint="A team's channel is told the events of its sessions and runs; the organisation's, everybody's.">
          {(p) => (
            <select {...p} value={f.team} onChange={(e) => set({ team: e.target.value })}>
              {organisation && <option value="">The organisation</option>}
              {teams.map((t) => (
                <option key={t} value={t}>
                  The team {t}
                </option>
              ))}
            </select>
          )}
        </Field>
      )}
      {!(channel && gitops) && (
        <>
          <Field label="Shape" hint="What the chat tool takes. A template of your own starts from a preset's.">
            {(p) => (
              <select {...p} value={f.shape} onChange={(e) => set({ shape: e.target.value })}>
                {presets.map((ps) => (
                  <option key={ps.name} value={ps.name}>
                    {PRESET_WORDS[ps.name] ?? ps.title}
                  </option>
                ))}
                <option value="template">A template of its own</option>
              </select>
            )}
          </Field>
          {f.shape !== "template" && (
            <p className="note">
              {presets.find((ps) => ps.name === f.shape)?.follows}, as of {presets.find((ps) => ps.name === f.shape)?.as_of}.{" "}
              <button type="button" className="link" onClick={() => set({ template: presets.find((ps) => ps.name === f.shape)?.template ?? "", shape: "template" })}>
                Copy into a template
              </button>
            </p>
          )}
          {f.shape === "template" && (
            <Field label="Template" hint="A JSON object. {{event}}, {{title}}, {{summary}}, {{link}}, {{team}}, {{session}}, {{session_title}}, {{trigger}}, {{state}}, {{person}}, {{handle}} and {{at}} stand only inside strings.">
              {(p) => <textarea {...p} className="mono" value={f.template} onChange={(e) => set({ template: e.target.value })} rows={12} spellCheck={false} />}
            </Field>
          )}
          <Field label="Someone who chose nothing" hint="Off: each person turns it on for the events they want. A chat channel is read by others.">
            {(p) => (
              <select {...p} value={f.defaultOn ? "on" : "off"} onChange={(e) => set({ defaultOn: e.target.value === "on" })}>
                <option value="off">Is not told on it</option>
                <option value="on">Is told on it</option>
              </select>
            )}
          </Field>
          <Field label="Accepts content" hint="On: agents may post their own text here with post_to_channel, asking first unless a rule allows it.">
            {(p) => (
              <select {...p} value={f.acceptsContent ? "on" : "off"} onChange={(e) => set({ acceptsContent: e.target.value === "on", ...(e.target.value === "on" ? {} : { acceptsSensitive: false }) })}>
                <option value="off">No, notices only</option>
                <option value="on">Yes, agents may post</option>
              </select>
            )}
          </Field>
          {f.acceptsContent && (
            <Field label="Also from sensitive sessions" hint="Off: a sensitive session cannot post here.">
              {(p) => (
                <select {...p} value={f.acceptsSensitive ? "on" : "off"} onChange={(e) => set({ acceptsSensitive: e.target.value === "on" })}>
                  <option value="off">No</option>
                  <option value="on">Yes</option>
                </select>
              )}
            </Field>
          )}
          {!channel && (
            <Field label="Signing key" hint="Empty, the plane mints one and shows it once. Where a relay issues its own, paste it: whsec_ and base64.">
              {(p) => <input {...p} type="password" value={f.secret} onChange={(e) => set({ secret: e.target.value })} spellCheck={false} autoComplete="off" />}
            </Field>
          )}
          <div className="actions">
            <button type="button" onClick={showSample} disabled={sample?.state === "asking"}>
              {sample?.state === "asking" ? "Filling it…" : "Preview with a sample"}
            </button>
          </div>
          {sample?.state === "done" && (
            <div className="check" role="status" aria-label="The sample, filled">
              <p>What a session waiting for an answer would post, naming you:</p>
              <pre className="mono manifest">{pretty(sample.body)}</pre>
            </div>
          )}
          {sample?.state === "failed" && (
            <p className="field-error" role="alert">
              {describeError(sample.error)}
            </p>
          )}
        </>
      )}
      <div className="actions">
        <button type="submit" className="primary" disabled={missing || lines.length === 0 || (!channel && !organisation && f.team === "")}>
          Preview the change
        </button>
        <button type="button" onClick={onDone}>
          Cancel
        </button>
      </div>
    </form>
  );
}
