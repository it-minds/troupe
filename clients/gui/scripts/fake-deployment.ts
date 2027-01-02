// A whole fake deployment on one machine, for looking at the GUI without a cluster.
//
//   pnpm fake            # then open the dev server and sign in to the URL it prints
//
// It is the same identity provider, plane and worker the tests use — so what you see
// here is what those assert, rather than a second mock that agrees with nothing.
// Approving the sign-in happens by itself a moment after the code appears, because
// there is no browser at the other end to click anything.

import { FakeDaemon, exampleFacts, exampleOnboarding } from "../packages/client/test/support/daemon.js";
import { FakeIdp } from "../packages/client/test/support/idp.js";
import { keptBy } from "../packages/client/test/support/kept.js";
import { longSession } from "../packages/client/test/support/long.js";
import { FakePlane, GATEWAY_DEFAULTS, GREETING_VIEW, SAMPLE_PICTURE } from "../packages/client/test/support/plane.js";
import { exampleProfiles } from "../packages/client/test/support/profiles.js";
import { FakeWorker } from "../packages/client/test/support/worker.js";

const origins = process.env["ORIGINS"]?.split(",") ?? ["http://localhost:5173", "http://127.0.0.1:5173"];

const idp = await FakeIdp.start();
// A browser client speaks the device grant to the provider directly, so the provider
// has to allow the GUI's origin as well as the plane does.
idp.corsOrigins = origins;
const worker = await FakeWorker.start({ deltaDelayMs: 25 });
// An organisation with a gateway of its own, so "Use organisation defaults" on the
// models panel has something to fill in. NO_CLIENT_DEFAULTS=1 is one that has set
// nothing, which is what hides the button.
const plane = await FakePlane.start({
  idp,
  worker,
  corsOrigins: origins,
  podTokenLifetime: 900,
  // The web app is the dev server itself, so a copied link's web line and the browser
  // build's "better in the app" line point somewhere real (#1118).
  app: `${origins[0]}/`,
  downloads: {
    version: "0.43.0-beta",
    page: "https://github.com/it-minds/troupe/releases/tag/v0.43.0-beta",
    windows: "https://github.com/it-minds/troupe/releases/download/v0.43.0-beta/Troupe_0.43.0_x64-setup.exe",
    macos: "https://github.com/it-minds/troupe/releases/download/v0.43.0-beta/Troupe_0.43.0_universal.dmg",
    linux: "https://github.com/it-minds/troupe/releases/download/v0.43.0-beta/Troupe_0.43.0_amd64.AppImage",
  },
  clientDefaults: process.env["NO_CLIENT_DEFAULTS"] ? { configured: false } : GATEWAY_DEFAULTS,
  // TEAMS=core,design puts everybody in both, so a new session asks which team it is for;
  // LISTS_ONE_TEAM=1 has the listing name only the first, so the plane's refusal asks instead.
  ...(process.env["TEAMS"] ? { teams: process.env["TEAMS"].split(",") } : {}),
  ...(process.env["LISTS_ONE_TEAM"] ? { listsOneTeam: true } : {}),
  // BEFORE_NOTIFICATIONS=1: a plane from before it kept what a person chose to be told of
  // (#1329), so the Notifications page keeps the platform's news with this computer's.
  ...(process.env["BEFORE_NOTIFICATIONS"] ? { beforeNotifications: true } : {}),
  ...(process.env["BEFORE_NEWS"] ? { beforeNews: true } : {}),
  // CHAT_CHANNELS=1: the administrator turned chat channels on (#1455), so the Notifications
  // page offers them; off, as a plane starts, it says nothing of chat.
  ...(process.env["CHAT_CHANNELS"] ? { chatChannels: true } : {}),
  // WEB_PUSH=1: the plane sends Web Push, and Alice's phone and a laptop are told by it, which
  // the Notifications page lists, names and removes (#1347).
  ...(process.env["WEB_PUSH"] ? { webPush: { publicKey: "BEl62iUYgUivxIkv69yViEuiBIa-Ib9-SkvMeAtA3LFgDzkrxZJjSgSnfckjBJuBkr3qBUYIHBQFLXYp5Nksh8U" } } : {}),
  // The plane's GitHub App: the team lists two repositories and every one of example-org's
  // docs owner, and a session on dev holds up to three; ux has no spec.github (#1207).
  github: { repositories: ["example-org/widgets", "example-org/gadgets", "example-docs/*"], profiles: { dev: 3 } },
  // UNPRICED=dev: some of the dev profile's calls this month had no price, which its page says.
  ...(process.env["UNPRICED"] ? { profileSpecs: exampleProfiles().map((p) => (p.name === process.env["UNPRICED"] ? { ...p, unpriced: { calls: 14, tokens: 182_400 } } : p)) } : {}),
  // SENSITIVE_SHARING=ask|deny: what the profiles say of sharing a sensitive session (#1239);
  // under ask a share waits for Bob, who administers the team.
  ...(process.env["SENSITIVE_SHARING"] === "ask" || process.env["SENSITIVE_SHARING"] === "deny"
    ? { sensitiveSharing: process.env["SENSITIVE_SHARING"], teamAdmins: ["bob@example.com"] }
    : {}),
  // The person's memory and artifacts are the ones the daemon below keeps, so the app shows
  // the same signed in, when it asks the plane, and offline, when it asks the daemon.
  keeper: (method, params) => keptBy(daemon)(method, params),
});

// Something to look at on the first screen. The oldest is a run whose turn the harness
// stopped, a tool that kept failing (Decision 750), so the list has a failure to show.
const stopped = plane.seed("alice@example.com", { title: "Weekly licence audit", profile: "dev", origin: { kind: "trigger", trigger: "weekly" } });
plane.fail(stopped.id, "tool_failures");
// Connections: two servers on dev that act as the person, one connected, and a trigger of
// theirs that names it and still wants their yes.
plane.seedConnection("alice@example.com", { server: "mail", connected: true, updated_at: "2026-12-20T09:00:00Z", summary: "Reads and sends your mail.", host: "mail.example.com" });
plane.seedConnection("alice@example.com", { server: "chat", summary: "Posts to your chat as you.", host: "chat.example.com" });
delete plane.seedOwnTrigger("alice@example.com", { name: "morning-mail", team: "core", connections: ["mail"] }).made;
const rewrite = plane.seed("alice@example.com", { title: "Rewrite the placement loop", profile: "dev" });
// It works on a clone of widgets at its root; Alice attaches gadgets from its Backstage (#1207).
rewrite.repositories = [{ owner: "example-org", name: "widgets", ref: null, path: ".", attached_by: "alice@example.com", attached_at: new Date().toISOString(), github: null }];
// WAKE_FULL=1: that session is asleep on a full dev profile, so opening it waits for a
// place (#1149), and the plane gives it a pod every twenty seconds it has waited, which
// starts it ten seconds later (#1289).
if (process.env["WAKE_FULL"]) {
  rewrite.state = "dormant";
  plane.setRoom("dev", { capacity: 1, active: 1 });
  setInterval(() => {
    if (rewrite.state !== "pending") return;
    plane.givePod(rewrite.id);
    setTimeout(() => plane.placeWaiting(rewrite.id), 10_000).unref?.();
  }, 20_000).unref?.();
}
plane.seed("alice@example.com", { title: "Nightly dependency sweep", profile: "ux", origin: { kind: "trigger", trigger: "nightly" } });
// The ux channel published v4 since that session started on v3: its panel says so, and
// Alice updates it from there (#1177).
plane.bundleCurrent.set("ux", 4);
// One on the team's profile that only Alice can open until she invites people (#1168), or
// gives it to the team from its ⋯ and takes it back (#1169).
plane.seed("alice@example.com", { title: "Draft the pricing memo", profile: "dev", visibility: "private" });
// A throwaway question and a persistent report (#1209): the first says when it goes and its head
// offers Erase now and Keep it; either is changed from its ⋯.
plane.seed("alice@example.com", { title: "Which port does the gateway listen on?", profile: "dev", lifespan: "throwaway" });
plane.seed("alice@example.com", { title: "Quarterly cost report", profile: "dev", lifespan: "persistent" });
// A session parked because dev no longer offers the agent it ran as (#1267): it says which agent
// is gone and offers dev's agents to move it to, after which it opens asleep.
plane.park(plane.seed("alice@example.com", { title: "Review the ledger PR", profile: "dev" }).id, "pr-reviewer");
// Two sessions their pods could not wake (#1459): one the plane tries again in three minutes,
// whose page says what failed and offers Try again, and one parked read-only for a restore
// that was refused, whose page says so with nothing to press.
plane.notWoken(plane.seed("alice@example.com", { title: "Move the ledger to Postgres", profile: "dev" }).id, {
  class: "object_missing",
  message: "its workspace archive is missing from storage",
  attempts: 3,
  next_in_ms: 180_000,
});
plane.notWoken(
  plane.seed("alice@example.com", { title: "Tidy the release notes", profile: "dev" }).id,
  { class: "restore_refused", message: "its workspace archive could not be unpacked: unsafe path", attempts: 3 },
  { parked: true },
);
// A session a records lookup made sensitive (#1239), where a publish was then refused: its row
// and head are marked, its transcript says when and draws the refusal; giving it to the team
// is refused or waits as SENSITIVE_SHARING says. Make it sensitive is on any other's ⋯.
const record = plane.seed("alice@example.com", {
  title: "Look Ann up in the records",
  profile: "dev",
  visibility: "private",
  sensitive: { at: new Date(Date.now() - 20 * 60_000).toISOString().replace(/\.\d+Z$/, "Z"), by: "mcp.records.lookup", how: "call" },
});
{
  const log = worker.sessions.get(record.id)!.log;
  log.append("tool_call_started", { call_id: "call_seed", name: "mcp.records.lookup", args: { name: "Ann" } });
  log.append("tool_call_completed", { call_id: "call_seed", name: "mcp.records.lookup", ok: true, content: "Ann Example, born 1980" });
  log.append("tool_call_started", { call_id: "call_pub", name: "publish_artifact", args: { title: "Ann" } });
  log.append("tool_call_completed", {
    call_id: "call_pub",
    name: "publish_artifact",
    ok: false,
    refused: "sensitive",
    content: "This session is sensitive since mcp.records.lookup read from it: publish_artifact is refused in a sensitive session by the profile dev (deny publish_artifact). It did not run. Say what is left undone; do not try to get around it.",
  });
}
// A tool's view (#1350): a call of a server's `greet` whose result has a page, framed under
// the call by "Show its view" at an address this fake serves; ui/initialize is answered with
// the theme, and its "Greet Bo" asks the person before it runs, every time. Its link,
// #/views/vw_fake_greeting in the console, opens it on its own page.
const greeting = plane.seed("alice@example.com", { title: "Greet the team", profile: "dev" });
plane.viewPages.set("greeting", GREETING_VIEW);
{
  const opened = {
    id: "vw_fake_greeting",
    kind: "server",
    server: "stub",
    tool: "greet",
    call_id: "call_greet",
    title: "Greeting",
    session_id: greeting.id,
    url: `${plane.baseUrl}/ui/greeting/`,
    link: `${plane.baseUrl}/console#/views/vw_fake_greeting`,
    blocked: [],
    expires_in: 7200,
  };
  worker.views.set(opened.id, opened);
  plane.views.set(opened.id, opened);
  const log = worker.sessions.get(greeting.id)!.log;
  log.append("tool_call_started", { call_id: "call_greet", name: "mcp.stub.greet", args: { name: "Ada" } });
  log.append("tool_call_completed", {
    call_id: "call_greet",
    name: "mcp.stub.greet",
    ok: true,
    content: "Hello, Ada!",
    view: { id: opened.id, server: "stub", link: opened.link, blocked: [] },
  });
}
// A report built from a fetched page and published, which the harness proposes to rerun
// every Monday (#1208): the card to answer. `report: daily` in any team session makes
// another; `report: unavailable` one its profile would stop. PROPOSALS_GITOPS=1 plays a
// plane whose triggers are a repository's, whose yes hands over the file.
const numbers = plane.seed("alice@example.com", { title: "Weekly numbers", profile: "dev", visibility: "private" });
await worker.seedReport(numbers.id, "alice@example.com", "every Monday");
plane.proposalsGitops = Boolean(process.env["PROPOSALS_GITOPS"]);
// One a yes turned on before (#1235): on Your triggers, to switch off or remove; the card's
// yes adds another. OWN_TRIGGERS_GITOPS=1 refuses a change as a gitops plane does.
plane.seedOwnTrigger("alice@example.com", {
  name: "rerun-licence-audit",
  team: "core",
  last_run: { fired_at: new Date(Date.now() - 2 * 86_400_000).toISOString().replace(/\.\d+Z$/, "Z"), state: "done", session_id: stopped.id },
  // Its runs from their records (#1536): one whose session the sweep erased, read the same, and
  // one a lost pod interrupted.
  runs: [
    {
      id: "run-licence-2",
      fired_at: new Date(Date.now() - 2 * 86_400_000).toISOString().replace(/\.\d+Z$/, "Z"),
      state: "done",
      outcome: "done",
      session_id: "s-erased-run",
      session_erased: true,
      artifact_id: "art-licence-audit",
      artifact_version: 3,
      finish: { summary: "the licence audit is rebuilt", ran: "licences.exs over the lockfiles", passed: "every package has a licence", unverified: "the vendored fonts", needs: "none" },
      note: "A run of the trigger rerun-licence-audit ended done.\nIt published the artifact art-licence-audit, version 3.\n\nsummary: the licence audit is rebuilt",
    },
    { id: "run-licence-1", fired_at: new Date(Date.now() - 9 * 86_400_000).toISOString().replace(/\.\d+Z$/, "Z"), state: "failed", outcome: "interrupted", reason: "no pod held its session before the run ended: the pod lost it", session_id: stopped.id, session_erased: false, finish: null, note: "A run of the trigger rerun-licence-audit ended interrupted." },
  ],
});
plane.ownTriggersGitops = Boolean(process.env["OWN_TRIGGERS_GITOPS"]);
// RUNS=10: every ten seconds a run of a trigger that names Alice ends, done and failed by
// turns, and her open app is told unless its Notifications page has that row off (#1329).
if (process.env["RUNS"]) {
  let n = 0;
  setInterval(
    () => {
      n += 1;
      const failed = n % 2 === 0;
      plane.endRun("alice@example.com", {
        run_id: `run-${n}`,
        session_id: stopped.id,
        team: "core",
        trigger: "weekly",
        state: failed ? "failed" : "done",
        done_reason: failed ? null : "finished",
        failed_reason: failed ? "the budget ran out" : null,
        pull_request: null,
        ended_at: new Date().toISOString(),
      });
    },
    Math.max(1, Number(process.env["RUNS"]) || 10) * 1000,
  ).unref?.();
}
// The plane says its own sessions' news and records each delivery (#1345): the Notifications
// page lists what it sent Alice, one told and one that found no app open. PLANE_EVENTS=10:
// every ten seconds one of her sessions waits, ends a turn or stops a loop, by turns.
plane.delivered("alice@example.com", { event: "waiting", session_id: numbers.id, team: "core" }, true);
plane.delivered("alice@example.com", { event: "run_failed", session_id: stopped.id, team: "core", trigger: "weekly" }, false);
if (process.env["PLANE_EVENTS"]) {
  let n = 0;
  const said = [
    { event: "waiting", state: "waiting", reason: "question" },
    { event: "turn_ended", state: "idle", reason: null },
    { event: "loop_stopped", state: "idle", reason: "goal_complete" },
  ];
  setInterval(
    () => {
      const e = said[n % said.length]!;
      n += 1;
      plane.sessionEvent("alice@example.com", { id: `${numbers.id}:seq:${n}`, session_id: numbers.id, team: "core", ...e });
    },
    Math.max(1, Number(process.env["PLANE_EVENTS"]) || 10) * 1000,
  ).unref?.();
}
if (process.env["WEB_PUSH"]) {
  plane.pushSubscriptions.push(
    { id: "dev-phone", subject: "alice@example.com", endpoint: "https://fcm.googleapis.com/fcm/send/phone", p256dh: "", auth: "", name: "Phone", added_at: new Date(Date.now() - 6 * 86_400_000).toISOString() },
    { id: "dev-laptop", subject: "alice@example.com", endpoint: "https://updates.push.services.mozilla.com/wpush/v2/laptop", p256dh: "", auth: "", name: null, added_at: new Date(Date.now() - 86_400_000).toISOString() },
  );
}
// Platform news: a message from the organisation shows as a card over the app, with a
// second behind it. NEWS=0 is a plane with none; NEWS=important adds one that is answered
// before anything else; NEWS_EVERY=20 has an administrator write another every twenty
// seconds, which reaches the open app on its watch; BEFORE_NEWS=1 is a plane from before it.
plane.news.names = { "alice@example.com": "Alice Example", "bob@example.com": "Bob Example" };
if (process.env["NEWS"] !== "0") {
  plane.news.seed({
    title: "The platform is upgraded on Friday at 18:00",
    body: "Sessions on the platform **sleep for about ten minutes** while it restarts, and wake where they were.\n\n- Sessions on your own computer are not touched.\n- A trigger that would fire meanwhile fires after.\n\nQuestions go to `#platform`.",
    created_by: "bob@example.com",
    show_from: new Date(Date.now() - 3 * 3_600_000).toISOString(),
    retire_at: new Date(Date.now() + 3 * 86_400_000).toISOString(),
  });
  plane.news.seed({ title: "A new profile, research, is open to every team", body: "It reads the web and writes nothing outside its session. Pick it under **Profiles**.", show_from: new Date(Date.now() - 3_600_000).toISOString() });
  if (process.env["NEWS"] === "important") {
    plane.news.seed({
      title: "Sign in again before Monday",
      body: "The identity provider moves on Monday at 08:00. Sign out and in once before then, or the app asks you to in the middle of your work.",
      tone: "important",
      created_by: "bob@example.com",
    });
  }
}
if (process.env["NEWS_EVERY"]) {
  let n = 0;
  setInterval(
    () => {
      n += 1;
      plane.news.put("bob@example.com", null, { title: `Message ${n} from the organisation`, body: "Written while the app was open.", tone: n % 3 === 0 ? "important" : "info" });
    },
    Math.max(1, Number(process.env["NEWS_EVERY"]) || 20) * 1000,
  ).unref?.();
}
// The people the identity record names, as SCIM or a sign-in left them (troupe #931).
plane.names.set("alice@example.com", "Alice Example");
plane.names.set("bob@example.com", "Bob Example");
const waiting = plane.seed("bob@example.com", { title: "Migrate the ledger table", profile: "dev" });

// One of them stopped on an approval, so the inbox has something in it.
const session = worker.sessions.get(waiting.id)!;
const bob = { kind: "user", subject: "bob@example.com", display_name: "Bob Example" };
session.log.append("input_accepted", { command_id: "c-seed", author: "bob@example.com" }, bob);
session.log.append("user_input", { source: "user", text: "drop the old index" }, bob);
session.approvals.set("call-seed", { tool: "shell", args: { command: "psql -c 'drop index ledger_old'" }, resolvedBy: null, decision: null });
session.pendingApprovalCount = 1;
session.status = "waiting";
session.log.append("approval_requested", {
  call_id: "call-seed",
  tool: "shell",
  args: { command: "psql -c 'drop index ledger_old'" },
  agent_path: ["root"],
});

// Nobody is going to click the provider's page, so approve shortly after it is asked for.
setInterval(() => idp.approve("alice@example.com", "Alice Example"), 500).unref?.();

// A daemon for this computer's half, with a repository whose start asks the onboarding
// questions and then the brief's (Decision 835): Claude Code's and Cursor's files, nothing
// onboarded, a brief an older survey wrote, and facts with each status for the memory
// view (troupe #248). Another repository has no brief, so a start there starts the
// librarian by itself.
// FIRST_RUN=1: this computer has not been set up, so the rail carries setup's card (#1199).
const daemon = new FakeDaemon({ osUser: "ada", ...(process.env["FIRST_RUN"] ? { firstRun: true } : {}) });
await daemon.start();
daemon.onboarding["/home/ada/repo"] = exampleOnboarding({ briefOutdated: true });
daemon.memory["/home/ada/repo"] = { status: "fresh", built_at: "2026-10-08T09:00:00Z", facts: exampleFacts() };
daemon.memory["/home/ada/project"] = { status: "absent" };
// A schedule on this computer (troupe #1282), with a run whose session is on the list, and
// a daemon that does not start at login, so the Schedules page says it runs only while up.
const nightly = daemon.seed("/home/ada/repo", { origin: { kind: "schedule", schedule: "nightly-tests" }, state: "dormant", title: "Nightly tests" });
daemon.schedules.seed({
  name: "nightly-tests",
  cron: "0 2 * * *",
  prompt: "Run the tests and say what failed.",
  allow: ["shell(mix test)"],
  max_turns: 20,
  last_run: { at: "2026-12-04T02:00:00Z", session_id: nightly.id, ended: "done", detail: null },
});
daemon.schedules.seed({ name: "monday-summary", cron: "0 7 * * 1", enabled: false, prompt: "Summarise what changed last week." });
// The person's artifacts and memory, for the app's Artifacts and Memory views (troupe #62,
// #55): one of each audience, and memory at three levels with a topic two of them share.
// Who reads each is a set (troupe #1238): its teams and the organisation switch; the person
// is in core and design, and the dev profile is granted to core and clinics, so an artifact
// a dev session published may be given to clinics too, and its picker finds Dana, whom dev covers.
const day = (n: number): string => new Date(Date.now() - n * 24 * 3600 * 1000).toISOString();
const artifact = (over: Record<string, unknown>): Record<string, unknown> => ({
  kind: "html",
  visibility: "organisation",
  owner: { subject: "bob@example.com", display_name: "Bob" },
  mine: false,
  origin: { session_id: "20261026T090000-a1b2c3", profile: "dev", agent: "agent:writer", where: "laptop" },
  team: "core",
  version: 1,
  current: 1,
  pinned: null,
  bytes: 48_213,
  url: `https://artifacts.example.test/a/${String(over["id"])}/`,
  created_at: day(30),
  published_at: day(0),
  may_delete: false,
  ...over,
});
daemon.artifacts = [
  artifact({
    id: "art-weekly",
    title: "Weekly licence audit, October",
    kind: "markdown",
    // Published from a session on the list, so Open session has one to open; the others name one that is gone.
    origin: { session_id: stopped.id, profile: "dev", agent: "agent:writer", where: "pod" },
    version: 3,
    current: 3,
    files: [
      { path: "audit.md", text: "# Weekly licence audit\n\nThree packages changed licence this week; none is copyleft.\n" },
      { path: "packages.csv", text: "package,before,after\nleft-pad,MIT,MIT\nfast-json,BSD-2,MIT\n" },
    ],
  }),
  artifact({ id: "art-ledger", title: "Ledger migration plan", visibility: "private", teams: ["core", "clinics"], scope: "team:core", published_at: day(2) }),
  // A second of the person's teams under Your teams, so it offers a chip per team (#978).
  artifact({ id: "art-oncall", title: "On-call handover", kind: "markdown", visibility: "private", teams: ["design"], scope: "team:design", published_at: day(5) }),
  artifact({ id: "art-interviews", title: "Field interview guide", kind: "file", visibility: "private", shared: true, role: "view", published_at: day(4) }),
  artifact({ id: "art-mine", title: "Placement loop benchmarks", mine: true, role: "owner", owner: { subject: "alice@example.com", display_name: "Alice" }, teams: ["core"], version: 2, current: 2, published_at: day(12), may_delete: true }),
  // A second the audit published, so its Files pane lists two under Published (#1471).
  artifact({ id: "art-licence-table", title: "Licence changes, as a table", kind: "file", origin: { session_id: stopped.id, profile: "dev", agent: "agent:writer", where: "pod" }, published_at: day(1) }),
];
daemon.myTeams = ["core", "design"];
// The audit's working files (#1471), for the Files pane and its viewer: the report in
// Markdown, the script that built it and its table, each changed a while ago.
{
  const audit = worker.sessions.get(stopped.id)!;
  const files: Array<[string, string, number]> = [
    ["report/audit.md", "# Weekly licence audit\n\nThree packages changed licence this week; **none is copyleft**.\n\n| package | before | after |\n| --- | --- | --- |\n| fast-json | BSD-2 | MIT |\n", 3],
    ["report/audit.py", 'import csv\n\n\ndef changed(rows):\n    """The packages whose licence moved."""\n    return [r for r in rows if r["before"] != r["after"]]\n', 26],
    ["report/packages.csv", "package,before,after\nleft-pad,MIT,MIT\nfast-json,BSD-2,MIT\n", 50],
  ];
  for (const [path, text, hours] of files) {
    audit.files.set(path, text);
    audit.modified.set(path, new Date(Date.now() - hours * 3600_000).toISOString());
  }
}
daemon.profileTeams = { dev: ["core", "clinics"] };
daemon.coveredPeople = [{ subject: "dana@example.com", display_name: "Dana Example", email: "dana@example.com" }];
// A picture its publisher sent for one card (troupe #977), served by the fake plane as the
// artifacts host would serve it; the others keep the placeholder.
plane.pictures.set("art-ledger", SAMPLE_PICTURE);
daemon.artifacts![1]!["thumbnail_url"] = `${plane.baseUrl}/t/art-ledger/1`;
// RETENTION=1 is a plane whose administrator set both artifact retention periods (#981):
// 90 days for old versions, 60 for one nobody opens. Unset, both are off and nothing new is shown.
if (process.env["RETENTION"]) {
  const later = (n: number): string => new Date(Date.now() + n * 24 * 3600 * 1000).toISOString();
  const retention = { versions_days: 90, unopened_days: 60 };
  for (const a of daemon.artifacts) Object.assign(a, { retention, goes_at: later(a["id"] === "art-mine" ? 48 : 60) });
  Object.assign(daemon.artifacts[0]!, { version_goes_at: { "1": later(75), "2": later(88) } });
}
// Who the share picker finds, and a thread on one artifact (troupe #62).
const findable = [
  { subject: "bob@example.com", display_name: "Bob Example", email: "bob@example.com" },
  { subject: "carol@example.com", display_name: "Carol Example", email: "carol@example.com" },
];
plane.people = findable;
daemon.people = findable;
daemon.artifactComments.set("art-weekly", [{ id: "c-1", author: { subject: "bob@example.com", display_name: "Bob Example" }, body: "fast-json moved to MIT: does legal need to know?", created_at: day(1) }]);
// A pod fetches an artifact into a session from the plane, which keeps the daemon's here.
worker.artifactSource = (_subject, id, version) => {
  const a = daemon.artifacts?.find((x) => x["id"] === id);
  if (!a) return null;
  const files = (a["files"] as Array<{ path: string; text: string }> | undefined) ?? [];
  return { id, title: String(a["title"]), version: version ?? Number(a["current"] ?? a["version"]), files };
};
daemon.own = { version: 2, text: "## Tone\n\nKeep answers short. Full sentences when drafting for somebody else.\n\n## Tools\n\nUse pnpm, never npm." };
daemon.ownVersions.push({ version: 1, text: "## Tone\n\nKeep answers short.", by: "alice@example.com", at: day(9) });
daemon.ownAbove = [
  { scope: "organisation", name: null, version: 4, text: "## Tone\n\nPlain English, short sentences, no exclamation marks.\n\n## Dates\n\nISO dates everywhere: 2026-10-26." },
  { scope: "team", name: "core", version: 2, text: "## Releases\n\nA release is cut from main on Tuesdays, never on a Friday." },
];
// What an agent of the person's proposed for core's memory and the organisation's (troupe
// #55): one awaiting review, and one a platform admin declined with a reason.
daemon.ownProposals = [
  { id: "p-core-1", scope: "team", team: "core", topic: "Releases", entry: "Tag the release before the changelog is written.", session_id: "s-parser", agent: "build", where: "machine", by: "alice@example.com", state: "pending", at: day(1), decided_by: null, decided_at: null, reason: null, version: null, message: "Your proposal for the team core's memory under Releases is awaiting review." },
  { id: "p-org-1", scope: "organisation", team: null, topic: "Dates", entry: "Write dates as 26 October 2026.", session_id: "s-notes", agent: "root", where: "machine", by: "alice@example.com", state: "declined", at: day(3), decided_by: "root@example.com", decided_at: day(2), reason: "ISO dates stay: tools read them.", version: null, message: "Your proposal for the organisation's memory under Dates (\"Write dates as 26 October 2026.\") was declined by root@example.com: ISO dates stay: tools read them." },
];
// A session whose log its agent cannot read (troupe #1053): a message offers to wake it
// past the event, and the transcript then says where it was skipped.
const unreadable = daemon.seed("/home/ada/ledger");
daemon.say(unreadable.id, "Copied the ledger table.");
daemon.unreadable(unreadable.id);
const notes = daemon.seed("/home/ada/notes");
// A scratchpad to look at (issue #472): a plan the agent showed and then wrote again, and
// a table beside it.
notes.scratch.show(notes.log, { name: "plan.md", title: "Migration plan", content: "# Migration plan\n\n- copy the ledger table\n- drop the old index\n" }, "call-plan-1");
notes.scratch.show(notes.log, { name: "rows.csv", title: "Rows moved", content: "table,rows\nledger,1204\naudit,88\n" }, "call-rows-1");
notes.scratch.show(
  notes.log,
  { name: "plan.md", title: "Migration plan", content: "# Migration plan\n\n1. copy the ledger table\n2. check the counts in `rows.csv`\n3. drop the old index\n" },
  "call-plan-2",
);
// A task list the person can change from the backstage's Tasks pane (troupe #1032).
daemon.todos(notes.id, [
  { id: "t1", content: "copy the ledger table", status: "completed" },
  { id: "t2", content: "check the counts in rows.csv", status: "in_progress" },
  { id: "t3", content: "drop the old index", status: "pending" },
]);
// An approval of a plain tool, which "Always allow" answers with a rule of the person's
// (troupe #920): the Rules panel under This computer lists it afterwards.
daemon.askTool(notes.id, "write_file", { path: "plan.md" });
// The publication gate (troupe #1238), in a session of its own: a new version of one of the
// person's, which keeps who reads it and asks nothing of it, and a new artifact, whose
// sharing menu has the teams granted the session's profile ticked.
const publishing = daemon.seed("/home/ada/reports");
daemon.askPublish(publishing.id, { title: "Placement loop benchmarks", kind: "html", files: 2, id: "art-mine", access: "the core team and 2 people; a view link", note: "November's run" });
daemon.askPublish(publishing.id, { title: "Clinic capacity", kind: "markdown", files: 1, teams: ["core", "clinics"] });
// Frames (issue #474): a turn to read in /home/ada/parser, its working one strip above an
// answer with a table, a nested list and fenced code, a diff and a csv; and the same turn
// played live whenever something is sent there, so its reasoning streams and the curtain
// line says what runs.
const parser = daemon.seed("/home/ada/parser", { scripted: true });
const PARSER_ANSWER = [
  "## Fixed",
  "",
  "The parser kept every line but the **last**: `split/2` dropped the trailing one. It keeps it now, and the test that caught it passes.",
  "",
  "| file | change | why |",
  "|---|:---:|---|",
  "| lib/p.ex | +1 −1 | keep the last line |",
  "| test/p_test.exs | +4 | the line that was dropped |",
  "",
  "- checked the parser",
  "  - and its test",
  "    - and the fixture it reads",
  "- ran `mix test`",
  "",
  "```elixir lib/p.ex",
  "def parse(text), do: String.split(text, \"\\n\")",
  "```",
  "",
  "```diff",
  "--- a/lib/p.ex",
  "+++ b/lib/p.ex",
  "@@ -1,3 +1,3 @@",
  " defmodule P do",
  "-  def parse(text), do: text |> String.split(\"\\n\") |> Enum.drop(-1)",
  "+  # The last line is a line too: String.split/2 keeps what follows the final newline, and a caller that wants it gone trims it there, where it knows why.",
  "+  def parse(text), do: String.split(text, \"\\n\")",
  " end",
  "```",
  "",
  "```csv",
  "test,before,after",
  "keeps the last line,fail,pass",
  "empty input,pass,pass",
  "```",
  "",
  "How a line goes through it now:",
  "",
  "```mermaid",
  "flowchart LR",
  "  input[text] --> split[String.split] --> lines[every line, the last too]",
  "```",
].join("\n");

/** One turn in /home/ada/parser: at once for the log, or live, a step at a time, with what only a live turn streams. */
function rehearse(text: string, live: boolean): void {
  const s = parser;
  const as = { kind: "user", subject: "ada" };
  const say = (type: string, data: Record<string, unknown>) => () => void s.log.append(type, data, type === "user_input" ? as : undefined);
  const now = (type: string, data: Record<string, unknown>) => () => void (live && daemon.ephemeral(s, type, data));
  // `fields` are what the harness puts beside `ok`: the skill a `skill` call read.
  const call = (id: string, name: string, args: Record<string, unknown>, ok: boolean, content: string, ms: number, fields: Record<string, unknown> = {}): Array<[number, () => void]> => [
    [0, say("tool_call_started", { call_id: id, name, args })],
    [ms, say("tool_call_completed", { call_id: id, name, ok, content, ...fields })],
  ];
  const tag = Date.now().toString(36);
  const steps: Array<[number, () => void]> = [
    [0, say("user_input", { source: "user", text })],
    [0, now("agent_state", { state: "thinking" })],
    [900, now("llm_delta", { kind: "reasoning", text: "The test says the parser loses the last line of its input. " })],
    [1400, now("llm_delta", { kind: "reasoning", text: "Read the parser before touching it, then run the tests." })],
    // The log keeps the reasoning in the reply (troupe #659), which a replay draws.
    [
      1200,
      say("llm_response", {
        message: {
          role: "assistant",
          content: [
            { type: "reasoning", provider: "openai", text: "The test says the parser loses the last line of its input. Read the parser before touching it, then run the tests." },
            { type: "text", text: "Looking at the parser first." },
          ],
        },
      }),
    ],
    [0, now("agent_state", { state: "acting" })],
    // The skill the repository gives for Elixir, and its issue tracker's MCP server: the
    // backstage's Tools pane counts both (troupe #1380).
    ...call(`skill-${tag}`, "skill", { name: "elixir-style" }, true, "# Elixir style\n\nPattern-match in the head; pipe from data.", 300, { skill: "elixir-style" }),
    ...call(`issue-${tag}`, "mcp.tracker.get_issue", { id: "PARSER-12" }, true, "PARSER-12: the parser drops the last line", 400),
    ...call(`ls-${tag}`, "list_files", { path: "lib" }, true, "lib/p.ex\nlib/q.ex\nlib/r.ex", 700),
    ...call(`nope-${tag}`, "read_file", { path: "nope.ex" }, false, "No such file: nope.ex", 300),
    ...call(`read-${tag}`, "read_file", { path: "lib/p.ex" }, true, '1\tdefmodule P do\n2\t  def parse(text), do: text |> String.split("\\n") |> Enum.drop(-1)\n3\tend', 500),
    [0, now("agent_state", { state: "thinking" })],
    [1500, say("llm_response", { message: { role: "assistant", content: [] } })],
    [0, now("agent_state", { state: "acting" })],
    ...call(`test-${tag}`, "shell", { command: "mix test" }, true, "....\nFinished in 0.04 seconds\n4 tests, 0 failures", 3500),
    [0, now("agent_state", { state: "thinking" })],
    [1500, say("llm_response", { message: { role: "assistant", content: [{ type: "text", text: PARSER_ANSWER }] }, usage: { input_tokens: 9_400, cache_read: 31_000 } })],
    // How full the window is after the call, as the harness says it (troupe #920).
    [0, now("context_status", { window_tokens: 200_000, used_tokens: 40_400 })],
    [0, say("turn_ended", { turn: { calls: 4, input_tokens: 9_400, cache_read: 31_000, cache_write: 0, output_tokens: 820, cost_micros: 41_000, unpriced: 0 } })],
    [0, now("agent_state", { state: "idle" })],
  ];
  if (!live) return void steps.forEach(([, step]) => step());
  let at = 0;
  for (const [wait, step] of steps) setTimeout(step, (at += wait));
}
rehearse("fix the parser: it drops the last line", false);
// What is sent there is taken as the next turn's words, after the daemon has taken it.
const sent = new Map<string, string>();
parser.log.listen((e) => {
  if (e.type === "input_queued") sent.set(String(e.data["command_id"]), String(e.data["text"] ?? ""));
  if (e.type === "input_accepted") setTimeout(() => rehearse(sent.get(String(e.data["command_id"])) ?? "again", true), 0);
});
// Two long sessions of a thousand turns, about 10,000 events each (troupe #1182): one
// that never compacted, which opens from its first event, and one that compacted at turn
// 950 and opens from its checkpoint, the turns before it a press on Earlier away.
longSession(daemon.seed("/home/ada/long").log, 1000);
const compacted = daemon.seed("/home/ada/compacted");
longSession(compacted.log, 1000, { compactAt: 950 });
// The agents manager (troupe #503) with every layer to show: the built-ins, the
// repository's own reviewer, whose shell runs without asking, and a bundle's.
daemon.agents.files.push(
  {
    name: "review",
    layer: "project",
    workspace: "/home/ada/notes",
    text:
      "---\ndescription: Reviews the change on this branch and runs the tests; never edits.\nmode: primary\nmodel: cheap\n" +
      "tools:\n  - read_file\n  - grep\n  - glob\n  - shell\n  - finish\npermissions:\n  shell: auto\n  write_file: deny\n  edit_file: deny\nmax_turns: 30\n---\n" +
      "You review the change on this branch. Run the tests first, then read the diff against the task, and report what is wrong without fixing it.\n",
  },
  { name: "deploy", layer: "bundle", text: "---\ndescription: Ships a release the way the team does.\nmode: primary\n---\nYou deploy.\n" },
);

console.log(`
  identity provider  ${idp.issuer}
  worker pod         ${worker.endpoint}
  plane              ${plane.baseUrl}
  daemon             ws://127.0.0.1:${daemon.port}/v1/socket

  CORS allowlist     ${origins.join(", ")}

Sign in to the plane URL above. A browser is sent to the provider and straight back as
Alice; a device code approves itself.
Prompts understand six prefixes: "approve: <cmd>" asks for an approval,
"big: <label>" returns a tool result too large to inline, "show: <title>" puts
notes.md in the session's scratchpad (again for its next version), "spend:" runs
the session's 30-minute working limit out (it takes no more input after),
"write: <path> <text>" has the agent write a file, which an open editor sees, and
"quiet: …" answers without streaming.

This computer's daemon is a fake too: open the app at
  ${origins[0]}/#daemon=${daemon.port}:${daemon.token}
and a new session in /home/ada/repo asks to onboard Claude Code's and Cursor's files,
then to rewrite the brief; /memory there lists its facts. A new session in
/home/ada/project, which has no brief, starts the librarian by itself. Agents, in the
rail, manages the agents of /home/ada/notes: the built-ins, the repository's review and
a bundle's deploy. The session in /home/ada/notes has two documents in its scratchpad.
The session in /home/ada/parser shows a turn's frames; send it anything to watch one run.
/home/ada/long and /home/ada/compacted hold about 10,000 events each; the second opens
from its checkpoint, and Earlier at its top pages back.
`);
