// The service worker of the app's browser build (troupe #1315): what shows a Web Push when the
// app is closed, and opens the run's session when the notification is tapped.
//
// The plane sends a push when a run of a trigger that names the person ends, where its
// administrator has Web Push on: the same lifecycle the watch says as `trigger.run_ended`
// (which run, trigger and team, the session to open, how it ended), never what the session
// said. It is shown in the words the open app says it in (`runEndedWords` in @troupe/client,
// which a test holds this copy to), tagged with the session as the open app's are, so the
// two never stand side by side.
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

/** The notification for a push, or null for one that is not a run that ended. */
function noticeOf(e) {
  if (!e || typeof e.session_id !== "string" || typeof e.trigger !== "string") return null;
  var words = runEndedWords(e);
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
