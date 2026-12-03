// The service worker of the app's browser build (troupe #1315): what shows a Web Push when the
// app is closed, and opens the run's session when the notification is tapped.
//
// The plane sends a push when a run of a trigger that names the person ends, where its
// administrator has Web Push on: the same lifecycle the watch says as `trigger.run_ended`
// (which run, trigger and team, the session to open, how it ended), never what the session
// said. And when one of its sessions of theirs waits for them, ends a turn or stops a loop
// (troupe #1345): the plane's fixed payload, `{id, event, session_id, team, state, reason,
// link, at}`. Each is shown in the words the open app says it in (`runEndedWords`,
// `planeEventTitle` and `planeEventWords` in @troupe/client, which a test holds these copies
// to), tagged with the session as the open app's are, so the two never stand side by side.
//
// A plain script beside the bundle, not part of it: a worker is registered by its URL, and
// the one bundle has no second entry. It is registered only when a person turns push on.

"use strict";

/** What a notification says of a trigger's run that ended: by its trigger and team, done, or failed and why. */
function runEndedWords(e) {
  var title = e.team ? e.trigger + " in " + e.team : e.trigger;
  if (e.state === "failed") {
    var why = e.failed_reason || e.done_reason;
    return { title: title, body: "The run failed" + (why ? ": " + why : "") };
  }
  return { title: title, body: e.pull_request ? "The run is done, and opened " + e.pull_request : "The run is done" };
}

/** What a session's event is titled: a push carries no session title, so by its team. */
function planeEventTitle(e) {
  return e.team ? "A session in " + e.team : "A session";
}

/** What a notification says of a session's event: waiting, a turn's end, a loop's. */
function planeEventWords(e) {
  switch (e.event) {
    case "waiting":
      return e.reason === "question" ? "Waiting for you: a question" : "Waiting for you: an approval";
    case "turn_ended":
      if (e.reason === "agent_failed") return "The turn failed: the agent kept crashing and the session stopped";
      if (e.reason === "tool_failures") return "The turn failed: a tool kept failing";
      return "1 turn finished";
    case "loop_stopped":
      return e.reason === "goal_complete" ? "The loop is done: the goal is met" : "The loop stopped";
    default:
      return e.event === "run_failed" ? "The run failed" : "The run is done";
  }
}

var SESSION_EVENTS = ["waiting", "turn_ended", "loop_stopped"];

/** The notification for a push, or null for one that is neither a run that ended nor a session's event. */
function noticeOf(e) {
  if (!e || typeof e.session_id !== "string") return null;
  var words;
  if (typeof e.trigger === "string") words = runEndedWords(e);
  else if (typeof e.id === "string" && SESSION_EVENTS.indexOf(e.event) >= 0) words = { title: planeEventTitle(e), body: planeEventWords(e) };
  else return null;
  return {
    title: words.title,
    options: { body: words.body, tag: e.session_id, icon: "icon-192.png", data: { session_id: e.session_id } },
  };
}

/** Where a tap leads: the run's session, in this app, at the address its links use. */
function addressOf(sessionId, scope) {
  return new URL(sessionId ? "./#/session/" + encodeURIComponent(sessionId) : "./", scope).href;
}

self.addEventListener("install", function () {
  self.skipWaiting();
});

self.addEventListener("activate", function (event) {
  event.waitUntil(self.clients.claim());
});

self.addEventListener("push", function (event) {
  var e = null;
  try {
    e = event.data ? event.data.json() : null;
  } catch (_unread) {
    e = null;
  }
  var notice = noticeOf(e);
  if (notice) event.waitUntil(self.registration.showNotification(notice.title, notice.options));
});

self.addEventListener("notificationclick", function (event) {
  event.notification.close();
  var data = event.notification.data || {};
  var url = addressOf(data.session_id, self.registration.scope);
  event.waitUntil(
    self.clients.matchAll({ type: "window", includeUncontrolled: true }).then(function (windows) {
      // A window of the app already open is brought forward and led there; else a new one.
      for (var i = 0; i < windows.length; i++) {
        var w = windows[i];
        if ("focus" in w) {
          // A window this worker does not control yet cannot be led, and a new one is opened.
          return w
            .focus()
            .then(function (focused) {
              return focused && "navigate" in focused ? focused.navigate(url) : focused;
            })
            .catch(function () {
              return self.clients.openWindow(url);
            });
        }
      }
      return self.clients.openWindow(url);
    }),
  );
});
