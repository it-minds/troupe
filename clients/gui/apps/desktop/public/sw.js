// The service worker of the app's browser build (troupe #1315, #1420): what shows a Web Push
// when the app is closed, opens the session when the notification is tapped, counts the
// sessions waiting on the app's icon, and starts the installed app with no network.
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
// the one bundle has no second entry. It is registered on the first load over a secure
// origin (`push.ts`), whether push is on or not: an installed app with push off still starts
// offline, and a browser that wants a worker before it offers to install has one. Being
// there changes nothing about what is pushed: a person still turns push on.
//
// The app shell: on install, the page, the manifest and the icons go into a cache named by
// the release, which the build writes in for the token below (`vite.config.ts`), so a new
// release is a new worker, and its activation drops every other release's cache. Opening the
// page asks the network first and takes the cached page only when it does not answer; the
// page then says itself that Troupe needs the platform. Nothing else is touched: the hashed
// assets the server holds for a year and the browser keeps, and every call goes as it is.

"use strict";

var VERSION = "__TROUPE_VERSION__";
var SHELL_PREFIX = "troupe-shell-";
var SHELL = SHELL_PREFIX + VERSION;
var SHELL_FILES = ["./", "./index.html", "./manifest.webmanifest", "./favicon.svg", "./icon-192.png", "./icon-512.png", "./icon-512-maskable.png", "./apple-touch-icon.png"];

/** A file of the app's, by its address under the worker's scope. */
function here(file) {
  return new URL(file, self.registration.scope).href;
}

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
  // Feedback the person sent, raised or closed: about a session or none, opening the app.
  if (e && e.event === "feedback" && typeof e.id === "string") {
    return {
      title: "Your feedback",
      options: { body: e.state === "raised" ? "Raised as an issue" : "Closed", tag: e.id, icon: "icon-192.png", data: { session_id: null, event: "feedback" } },
    };
  }
  if (!e || typeof e.session_id !== "string") return null;
  var words;
  if (typeof e.trigger === "string") words = runEndedWords(e);
  else if (typeof e.id === "string" && SESSION_EVENTS.indexOf(e.event) >= 0) words = { title: planeEventTitle(e), body: planeEventWords(e) };
  else return null;
  return {
    title: words.title,
    options: { body: words.body, tag: e.session_id, icon: "icon-192.png", data: { session_id: e.session_id, event: typeof e.trigger === "string" ? "run_ended" : e.event } },
  };
}

/**
 * Where a tap leads: the session, in this app, at the address its links and the open app's
 * own notifications use. For a session waiting that is its ask: a session opens with its
 * open approvals and questions held at the foot of its transcript, in view.
 */
function addressOf(sessionId, scope) {
  return new URL(sessionId ? "./#/session/" + encodeURIComponent(sessionId) : "./", scope).href;
}

/** How many sessions wait for the person among the notifications shown: one per session, since each is tagged with it. */
function waitingCount(notifications) {
  return notifications.filter(function (n) {
    return n.data && n.data.event === "waiting";
  }).length;
}

/**
 * The count of sessions waiting, on the app's icon, where the browser badges one: as a
 * waiting push is shown, the waiting notifications this worker holds. Only with no window of
 * the app open: an open app counts from its list of sessions, which knows of those answered
 * elsewhere, and its number wins.
 */
function badgeWaiting() {
  var nav = self.navigator;
  if (!nav || typeof nav.setAppBadge !== "function") return Promise.resolve();
  return self.clients.matchAll({ type: "window", includeUncontrolled: true }).then(function (windows) {
    if (windows.length > 0) return undefined;
    return self.registration.getNotifications().then(function (shown) {
      return nav.setAppBadge(waitingCount(shown));
    });
  });
}

self.addEventListener("install", function (event) {
  self.skipWaiting();
  event.waitUntil(
    self.caches.open(SHELL).then(function (cache) {
      // File by file: one that does not come leaves the shell without it, never the worker
      // uninstalled, since the worker shows the person's pushes too.
      return Promise.all(
        SHELL_FILES.map(function (file) {
          return cache.add(here(file)).catch(function () {
            return undefined;
          });
        }),
      );
    }),
  );
});

self.addEventListener("activate", function (event) {
  event.waitUntil(
    self.caches
      .keys()
      .then(function (names) {
        return Promise.all(
          names
            .filter(function (name) {
              return name.indexOf(SHELL_PREFIX) === 0 && name !== SHELL;
            })
            .map(function (name) {
              return self.caches.delete(name);
            }),
        );
      })
      .then(function () {
        return self.clients.claim();
      }),
  );
});

/** Whether a request opens the app's page: a navigation of the window, never a frame's, an asset or a call. */
function opensThePage(request) {
  return request.mode === "navigate" && request.destination === "document";
}

self.addEventListener("fetch", function (event) {
  if (!opensThePage(event.request)) return;
  event.respondWith(
    self.fetch(event.request).catch(function (offline) {
      return self.caches.open(SHELL).then(function (cache) {
        return cache.match(here("./index.html")).then(function (page) {
          return page || cache.match(here("./"));
        }).then(function (page) {
          if (page) return page;
          throw offline;
        });
      });
    }),
  );
});

self.addEventListener("push", function (event) {
  var e = null;
  try {
    e = event.data ? event.data.json() : null;
  } catch (_unread) {
    e = null;
  }
  var notice = noticeOf(e);
  if (!notice) return;
  var shown = self.registration.showNotification(notice.title, notice.options);
  event.waitUntil(notice.options.data.event === "waiting" ? shown.then(badgeWaiting) : shown);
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
