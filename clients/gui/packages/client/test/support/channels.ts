// Webhook notification channels as the plane keeps them (`Troupe.Plane.Notifications.Instances`,
// troupe #1346): an administrator's channels, each person's choices and handle on them, and
// the template rule. One store for the fake admin's `admin.notification.*` and the fake
// plane's `me.notifications`, so a channel made in the console's fake is the one the desktop
// app's Notifications page lists.
//
// The presets are the plane's own files, read from its `priv/`, so the fake previews what
// the plane would post. A post goes nowhere: a URL whose path ends in `/gone` answers 410, one
// ending in `/broken` answers 500, any other 200. Since nothing here tells a channel of a real
// event, a channel given a URL that answers 410 stands for one the plane tried three times:
// it is gone at once, as the plane marks it after its attempts, and a new URL clears it.
//
// A person's own (troupe #1347) is a channel with an `owner`: at most three each, named
// `<their name>.<eight hex>`, told and listed to its owner alone, never in an administrator's
// listing.

import { readFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

export interface FakeChannel {
  name: string;
  url: string | null;
  preset: string | null;
  template: string | null;
  team: string | null;
  default_on: boolean;
  accepts_content: boolean;
  accepts_sensitive: boolean;
  state: "ok" | "gone";
  gone_reason: string | null;
  gone_at: string | null;
  key: { version: number | null; rotated_at: string | null; rotated_by: string | null };
  created_by: string | null;
  updated_at: string;
  /** On a gitops plane, the generation of the `NotificationChannel` resource it was read at. */
  resource_generation?: number | null;
  /** The person it is theirs alone, by subject; absent for an administrator's. */
  owner?: string | null;
}

/** How many webhooks of their own a person may have, as the plane says it. */
export const OWN_MOST = 3;

type Refused = { refused: { field: string; reason: string } };

export const PLACEHOLDERS = ["event", "title", "summary", "link", "team", "session", "session_title", "trigger", "state", "person", "handle", "at"];
export const PRESETS = ["troupe", "slack", "teams", "rocketchat"];

const priv = resolve(dirname(fileURLToPath(import.meta.url)), "../../../../../../apps/troupe_plane/priv/notification_presets");

/** A preset as `admin.notification.channel.presets` lists it, read from the plane's file. */
export function preset(name: string): { name: string; title: string; follows: string; as_of: string; documentation: string; template: string } {
  const data = JSON.parse(readFileSync(join(priv, `${name}.json`), "utf8")) as Record<string, unknown>;
  return {
    name: String(data["name"]),
    title: String(data["title"]),
    follows: String(data["follows"]),
    as_of: String(data["as_of"]),
    documentation: String(data["documentation"]),
    template: JSON.stringify(data["template"], null, 2),
  };
}

/** The plane's template rule: null where `text` keeps it, else the line that says which placeholder broke it, or where. */
export function templateProblem(text: string): string | null {
  if (text.length > 16_384) return `a template is at most 16384 bytes; this one is ${text.length}`;
  const inside = new Set<number>();
  let inString = false;
  for (let i = 0; i < text.length; i++) {
    const c = text[i];
    if (inString && c === "\\") {
      inside.add(i).add(i + 1);
      i++;
    } else if (c === '"') inString = !inString;
    else if (inString) inside.add(i);
  }
  const line = (at: number) => text.slice(0, at).split("\n").length;
  for (const m of text.matchAll(/\{\{([\s\S]*?)\}\}/g)) {
    const at = m.index ?? 0;
    if (!inside.has(at)) return `${m[0]} on line ${line(at)} stands outside a JSON string; a placeholder stands only inside one, as in "text": "${m[0]}"`;
    if (!PLACEHOLDERS.includes(m[1]!)) return `${m[0]} on line ${line(at)} is not a placeholder; they are ${PLACEHOLDERS.map((p) => `{{${p}}}`).join(" ")}`;
  }
  let document: unknown;
  try {
    document = JSON.parse(text);
  } catch {
    return "the template stops being JSON";
  }
  if (typeof document !== "object" || document === null || Array.isArray(document)) return "a template is a JSON object, { ... }, as a webhook takes";
  const keys = (v: unknown): string[] => (Array.isArray(v) ? v.flatMap(keys) : typeof v === "object" && v !== null ? Object.entries(v).flatMap(([k, x]) => [k, ...keys(x)]) : []);
  const bad = keys(document).find((k) => k.includes("{{"));
  return bad ? `the key "${bad}" holds a placeholder; one stands in a value, not a key` : null;
}

/** A template filled with `values`, every string JSON-escaped as the plane fills it. */
export function render(text: string, values: Record<string, string>): string {
  const fill = (v: unknown): unknown =>
    typeof v === "string" ? v.replace(/\{\{([a-z_]+)\}\}/g, (_w, name: string) => values[name] ?? "") : Array.isArray(v) ? v.map(fill) : typeof v === "object" && v !== null ? Object.fromEntries(Object.entries(v).map(([k, x]) => [k, fill(x)])) : v;
  return JSON.stringify(fill(JSON.parse(text)));
}

/** The plane's sample event: a session waiting for an answer, told to `person`. */
export function sample(team: string | null, person: string | null, handle: string | null): Record<string, string> {
  return {
    event: "waiting",
    title: "Waiting for you",
    summary: "waiting for an answer",
    link: "/app#/session/s-sample",
    team: team ?? "engineering",
    session: "s-sample",
    session_title: "A sample session",
    trigger: "",
    state: "waiting",
    person: person ?? "Sam Sample",
    handle: handle ?? "@sam",
    at: new Date().toISOString(),
  };
}

/** What a URL answers a post, here. */
function answers(url: string): number {
  const path = new URL(url).pathname;
  if (path.endsWith("/gone")) return 410;
  if (path.endsWith("/broken")) return 500;
  return 200;
}

function mint(): string {
  const bytes = new Uint8Array(32);
  globalThis.crypto.getRandomValues(bytes);
  return `whsec_${Buffer.from(bytes).toString("base64")}`;
}

export class FakeChannels {
  readonly channels: FakeChannel[] = [];
  /** Each person's handle on each channel, by subject then channel. */
  readonly handles = new Map<string, Map<string, string>>();
  /** Each person's choices on channels, `event:channel` to on or off, by subject. */
  readonly chosen = new Map<string, Map<string, boolean>>();
  /** Every post a test made, newest last: the channel, the body, and who asked. */
  readonly posted: Array<{ channel: string; body: string; by: string }> = [];
  /** Whether a repository holds the channels, as on a gitops plane. */
  gitops = false;

  /** Put a channel there as it stands, for a test or a rig: no checks. */
  seed(fields: Partial<FakeChannel> & { name: string }): FakeChannel {
    const now = new Date().toISOString();
    const channel: FakeChannel = {
      url: "https://hooks.example.com/services/T000/B000/xyz",
      preset: "troupe",
      template: null,
      team: null,
      default_on: false,
      accepts_content: false,
      accepts_sensitive: false,
      state: "ok",
      gone_reason: null,
      gone_at: null,
      key: { version: 1, rotated_at: now, rotated_by: "alice@example.com" },
      created_by: "alice@example.com",
      updated_at: now,
      ...fields,
    };
    this.channels.push(channel);
    return channel;
  }

  get(name: unknown): FakeChannel | undefined {
    return this.channels.find((c) => c.name === name);
  }

  /** A channel as a listing says it: the URL's host and never the rest, the key's version and never the key. */
  row(c: FakeChannel): Record<string, unknown> {
    const { url, resource_generation: _generation, owner: _owner, ...rest } = c;
    return { ...rest, scope: c.team ? "team" : "organisation", host: url ? new URL(url).hostname : null, has_url: url !== null };
  }

  /** Those of `teams` and the organisation's, or every one where `teams` is null. */
  visible(teams: string[] | null): FakeChannel[] {
    return this.channels.filter((c) => !c.owner && (teams === null || (c.team !== null && teams.includes(c.team)))).sort((a, b) => a.name.localeCompare(b.name));
  }

  /** The channels a person in `teams` may choose: the organisation's and their teams', then their own. */
  forPerson(teams: string[], subject?: string): FakeChannel[] {
    const admins = this.channels.filter((c) => !c.owner && (c.team === null || teams.includes(c.team))).sort((a, b) => a.name.localeCompare(b.name));
    return subject === undefined ? admins : [...admins, ...this.own(subject)];
  }

  /** A person's own, by name. */
  own(subject: string): FakeChannel[] {
    return this.channels.filter((c) => c.owner === subject).sort((a, b) => a.name.localeCompare(b.name));
  }

  /** One of a person's own by its name or the name they gave it. */
  ownNamed(subject: string, name: unknown): FakeChannel | undefined {
    return this.own(subject).find((c) => c.name === name || c.name.split(".")[0] === name);
  }

  /** `me.notifications.channel.put`: one of the person's own made or changed, as the plane's checks say. */
  putOwn(subject: string, attrs: Record<string, unknown>): Refused | { channel: FakeChannel; created: boolean; secret?: string } {
    if ("team" in attrs) return { refused: { field: "team", reason: "a webhook of your own is yours alone and has no team" } };
    const existing = this.ownNamed(subject, attrs["name"]);
    if (existing) {
      if (attrs["secret"] != null) return { refused: { field: "secret", reason: "is set when a channel is made; remove it and add it again for a new key" } };
      const { name: _name, ...rest } = attrs;
      const changed = this.put(subject, { ...rest, name: existing.name });
      return "refused" in changed ? changed : { channel: changed.channel, created: false };
    }
    if (this.own(subject).length >= OWN_MOST) return { refused: { field: "channel", reason: `you have ${OWN_MOST} webhooks of your own, the most a person may have: remove one to add another` } };
    const label = attrs["name"];
    if (typeof label !== "string" || !/^[a-z][a-z0-9-]{0,39}$/.test(label)) return { refused: { field: "name", reason: "is lower-case letters, digits and hyphens, a letter first, at most 40" } };
    const bytes = new Uint8Array(4);
    globalThis.crypto.getRandomValues(bytes);
    const name = `${label}.${Buffer.from(bytes).toString("hex")}`;
    // Made under a name nobody has, so an administrator's of the same name is left alone.
    const made = this.put(subject, { ...attrs, name: `own-${Buffer.from(bytes).toString("hex")}` });
    if ("refused" in made) return made;
    made.channel.name = name;
    made.channel.owner = subject;
    return { channel: made.channel, created: true, ...(made.secret ? { secret: made.secret } : {}) };
  }

  /** A post of a real event to the channel, as the plane's delivery ends: delivered, or why not. */
  deliver(c: FakeChannel): { state: "delivered" | "undelivered" | "gone"; reason: string | null } {
    if (c.state === "gone" || !c.url) return { state: "gone", reason: "it is no longer there to tell" };
    const status = answers(c.url);
    if (status === 200) return { state: "delivered", reason: null };
    return { state: status === 410 ? "gone" : "undelivered", reason: `${new URL(c.url).hostname} answered ${status}` };
  }

  /** `admin.notification.channel.put`'s checks and write, for whoever may make it: the channel, a minted key, and what changed. */
  put(by: string, attrs: Record<string, unknown>): Refused | { channel: FakeChannel; created: boolean; secret?: string; changes: Record<string, { from: unknown; to: unknown }> } {
    const name = attrs["name"];
    const existing = this.get(name);
    if (!existing && (typeof name !== "string" || !/^[a-z][a-z0-9-]{0,39}$/.test(name))) return { refused: { field: "name", reason: "is lower-case letters, digits and hyphens, a letter first, at most 40" } };
    if (name === "app" || name === "push") return { refused: { field: "name", reason: `${name} is a channel every plane has built in; choose another name` } };
    const url = attrs["url"];
    if (url !== undefined) {
      if (typeof url !== "string" || !/^https?:\/\/[^/]+/.test(url)) return { refused: { field: "url", reason: "is an absolute http or https URL" } };
      if (/^https?:\/\/(localhost|127\.)/.test(url)) return { refused: { field: "url", reason: "is not loopback" } };
    } else if (!existing) return { refused: { field: "url", reason: "is the webhook's URL, as the chat tool gave it" } };
    if (attrs["preset"] != null && attrs["template"] != null) return { refused: { field: "template", reason: "an instance has a preset or a template of its own, not both" } };
    if (attrs["preset"] != null && !PRESETS.includes(String(attrs["preset"]))) return { refused: { field: "preset", reason: `is one of ${PRESETS.join(", ")}` } };
    if (typeof attrs["template"] === "string") {
      const problem = templateProblem(attrs["template"]);
      if (problem) return { refused: { field: "template", reason: problem } };
    }
    if (existing && "team" in attrs && (attrs["team"] ?? null) !== existing.team) return { refused: { field: "team", reason: "an instance's scope is fixed: delete it and make it again" } };
    if (existing && attrs["secret"] != null) return { refused: { field: "secret", reason: "is set when an instance is made; rotate it with admin.notification.channel.key.rotate" } };
    const now = new Date().toISOString();
    const before = existing ? audited(existing) : {};
    const channel = existing ?? this.seed({ name: String(name), url: null, preset: "troupe", team: (attrs["team"] as string | null) ?? null, created_by: by, key: { version: 1, rotated_at: now, rotated_by: by } });
    if (typeof url === "string" && url !== channel.url) {
      channel.url = url;
      channel.state = "ok";
      channel.gone_reason = null;
      channel.gone_at = null;
      if (answers(url) === 410) {
        channel.state = "gone";
        channel.gone_reason = `${new URL(url).hostname} answered 410`;
        channel.gone_at = now;
      }
    }
    if (typeof attrs["preset"] === "string") {
      channel.preset = attrs["preset"];
      channel.template = null;
    }
    if (typeof attrs["template"] === "string") {
      channel.template = attrs["template"];
      channel.preset = null;
    }
    if (typeof attrs["default_on"] === "boolean") channel.default_on = attrs["default_on"];
    if (typeof attrs["accepts_content"] === "boolean") channel.accepts_content = attrs["accepts_content"];
    if (typeof attrs["accepts_sensitive"] === "boolean") channel.accepts_sensitive = attrs["accepts_sensitive"];
    channel.updated_at = now;
    const changes = diff(before, audited(channel));
    const pasted = typeof attrs["secret"] === "string" && attrs["secret"] !== "";
    return { channel, created: !existing, changes, ...(existing || pasted ? {} : { secret: mint() }) };
  }

  /** `admin.notification.channel.key.rotate`: a new version, the key minted and answered once unless pasted. */
  rotate(by: string, channel: FakeChannel, secret: unknown): { secret?: string } {
    channel.key = { version: (channel.key.version ?? 0) + 1, rotated_at: new Date().toISOString(), rotated_by: by };
    return typeof secret === "string" && secret !== "" ? {} : { secret: mint() };
  }

  /** Forget a channel, and everybody's choices and handles for it. */
  delete(channel: FakeChannel): void {
    this.channels.splice(this.channels.indexOf(channel), 1);
    for (const handles of this.handles.values()) handles.delete(channel.name);
    for (const chosen of this.chosen.values()) for (const key of [...chosen.keys()]) if (key.endsWith(`:${channel.name}`)) chosen.delete(key);
  }

  /** The template a channel posts: its own, or its preset's. */
  template(c: FakeChannel): string {
    return c.template ?? preset(c.preset ?? "troupe").template;
  }

  /** A test: the sample posted once to the channel's URL, and what it answered. Never marks it gone. */
  test(c: FakeChannel, person: string | null, handle: string | null, by: string): { preview: string | null; delivered: boolean; reason: string | null } {
    if (c.state === "gone") return { preview: null, delivered: false, reason: `the channel is gone (${c.gone_reason}): give it a new URL` };
    if (!c.url) return { preview: null, delivered: false, reason: `the channel ${c.name} has no URL yet` };
    const body = render(this.template(c), sample(c.team, person, handle));
    this.posted.push({ channel: c.name, body, by });
    const status = answers(c.url);
    return status === 200 ? { preview: body, delivered: true, reason: null } : { preview: body, delivered: false, reason: `${new URL(c.url).hostname} answered ${status}` };
  }

  handleOf(subject: string, name: string): string | null {
    return this.handles.get(subject)?.get(name) ?? null;
  }

  setHandle(subject: string, name: string, handle: string): void {
    const handles = this.handles.get(subject) ?? new Map<string, string>();
    this.handles.set(subject, handles);
    if (handle.trim() === "") handles.delete(name);
    else handles.set(name, handle.trim());
  }

  /** Whether `subject` is told of `event` on the channel: what they chose, else its default. */
  wants(subject: string, event: string, c: FakeChannel): boolean {
    return this.chosen.get(subject)?.get(`${event}:${c.name}`) ?? c.default_on;
  }

  choose(subject: string, event: string, name: string, on: boolean): void {
    const chosen = this.chosen.get(subject) ?? new Map<string, boolean>();
    this.chosen.set(subject, chosen);
    chosen.set(`${event}:${name}`, on);
  }
}

function audited(c: FakeChannel): Record<string, unknown> {
  return { host: c.url ? new URL(c.url).hostname : null, preset: c.preset, template_bytes: c.template?.length ?? null, team: c.team, default_on: c.default_on, accepts_content: c.accepts_content, accepts_sensitive: c.accepts_sensitive, state: c.state };
}

function diff(before: Record<string, unknown>, after: Record<string, unknown>): Record<string, { from: unknown; to: unknown }> {
  const out: Record<string, { from: unknown; to: unknown }> = {};
  for (const k of new Set([...Object.keys(before), ...Object.keys(after)])) {
    if (JSON.stringify(before[k] ?? null) !== JSON.stringify(after[k] ?? null)) out[k] = { from: before[k] ?? null, to: after[k] ?? null };
  }
  return out;
}
