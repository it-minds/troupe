// The artifacts host's bridge to an artifact's shared state (troupe #1489), served at
// /_bridge.js. A page loads it with <script src="/_bridge.js"></script> and uses
// window.troupe.state:
//
//   get()                   -> Promise of {document, version, updated_by, updated_at}
//   put(document, version)  -> Promise of the new row; a stale version rejects with an
//                              Error whose code is "version_mismatch" and whose current is the
//                              row as it is now, to apply the change to and save again
//   onChange(fn)            -> fn({document, version, updated_by}) after a save this page did
//                              not make itself; answers a function that stops it
//
// Framed by a Troupe client that answers ui/initialize with the state, it speaks to that
// client over postMessage (troupe/state.put, troupe/state.changed). Opened on its own, it
// reads and saves at this host's /_state under the key in the page's own address, and reads
// again when the page comes back into view.
(function () {
  "use strict";
  if (window.troupe && window.troupe.state) return;

  var WAIT_MS = 800;
  var listeners = [];
  var seen = 0;
  var next = 1;
  var pending = {};

  function changed(row) {
    if (!row || typeof row.version !== "number" || row.version <= seen) return;
    seen = row.version;
    var said = { document: row.document, version: row.version, updated_by: row.updated_by || null };
    listeners.slice().forEach(function (fn) {
      try {
        fn(said);
      } catch (e) {
        setTimeout(function () {
          throw e;
        });
      }
    });
  }

  function mismatch(current) {
    var e = new Error("The state was saved by somebody else meanwhile: apply your change to theirs and save again.");
    e.code = "version_mismatch";
    e.current = current;
    return e;
  }

  // -- framed: the client's bridge ----------------------------------------------------

  function ask(method, params) {
    var id = "troupe-bridge-" + next++;
    return new Promise(function (resolve, reject) {
      pending[id] = { resolve: resolve, reject: reject };
      window.parent.postMessage({ jsonrpc: "2.0", id: id, method: method, params: params }, "*");
    });
  }

  window.addEventListener("message", function (e) {
    if (e.source !== window.parent || !e.data || e.data.jsonrpc !== "2.0") return;
    var m = e.data;
    if (m.method === "troupe/state.changed") return changed(m.params);
    var waiting = typeof m.id === "string" ? pending[m.id] : undefined;
    if (!waiting) return;
    delete pending[m.id];
    if (m.error) {
      var err = m.error.data && m.error.data.reason === "version_mismatch" ? mismatch(m.error.data) : new Error(m.error.message);
      waiting.reject(err);
    } else {
      waiting.resolve(m.result);
    }
  });

  // Whether a parent answers ui/initialize with the state, within a short wait.
  function framed() {
    if (window.parent === window) return Promise.resolve(null);
    return new Promise(function (resolve) {
      var done = false;
      var timer = setTimeout(function () {
        done = true;
        resolve(null);
      }, WAIT_MS);
      ask("ui/initialize", { protocolVersion: "2026-01-26", appInfo: { name: "troupe-bridge", version: "1" }, appCapabilities: {} }).then(
        function (result) {
          if (done) return;
          clearTimeout(timer);
          var state = result && result.hostContext && result.hostContext.troupe && result.hostContext.troupe.state;
          resolve(state ? { state: state } : null);
        },
        function () {
          if (done) return;
          clearTimeout(timer);
          resolve(null);
        }
      );
    });
  }

  // -- on its own: this host's /_state under the page's key ---------------------------

  function query() {
    var path = window.location.pathname;
    var keyed = /^\/a\/([^/]+)\/v(\d+)\/~([^/]+)\//.exec(path);
    if (keyed) return "?a=" + keyed[1] + "&v=" + keyed[2] + "&k=" + keyed[3];
    var view = /^\/ui\/([^/]+)\//.exec(path);
    if (view) return "?ui=" + view[1];
    return null;
  }

  function route(method, body) {
    var q = query();
    if (!q) return Promise.reject(new Error("This page's address carries no key to its state: open the artifact from Troupe."));
    var init = { method: method, credentials: "omit", cache: "no-store" };
    if (body !== undefined) {
      init.headers = { "content-type": "application/json" };
      init.body = JSON.stringify(body);
    }
    return fetch("/_state" + q, init).then(function (r) {
      return r.json().then(function (answer) {
        if (r.ok) return answer;
        if (answer && answer.error === "version_mismatch") throw mismatch(answer);
        throw new Error((answer && answer.reason) || "The state could not be reached (" + r.status + ").");
      });
    });
  }

  // -- the one object ------------------------------------------------------------------

  var how = framed();

  function get() {
    return how.then(function (f) {
      if (!f) return route("GET");
      return f.state;
    }).then(function (row) {
      if (row && typeof row.version === "number" && row.version > seen) seen = row.version;
      return row;
    });
  }

  function put(document, version) {
    return how.then(function (f) {
      return f ? ask("troupe/state.put", { document: document, version: version }) : route("PUT", { document: document, version: version });
    }).then(function (row) {
      if (row && row.version > seen) seen = row.version;
      return row;
    });
  }

  // On its own nothing tells the page of another's save: it reads again when it is looked at.
  how.then(function (f) {
    if (f) return;
    var again = function () {
      if (document.visibilityState === "visible") route("GET").then(changed, function () {});
    };
    window.addEventListener("focus", again);
    document.addEventListener("visibilitychange", again);
  });

  window.troupe = window.troupe || {};
  window.troupe.state = {
    get: get,
    put: put,
    onChange: function (fn) {
      listeners.push(fn);
      return function () {
        listeners = listeners.filter(function (l) {
          return l !== fn;
        });
      };
    },
  };
})();
