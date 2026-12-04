// The page's start: the editor in `#editor`, speaking only to the window that framed it.
// A message from anywhere else is not read, and every message goes to that window alone; the
// target is `*` because a sandboxed frame cannot name its parent's origin, and nothing but
// the parent holds the window it is sent to.

import "./editor.css";
import { startEditor } from "./editor";

const root = document.getElementById("editor");
const parent = window.parent;
if (root && parent !== window) {
  startEditor(root, {
    post: (m) => parent.postMessage(m, "*"),
    listen: (on) =>
      window.addEventListener("message", (e: MessageEvent) => {
        if (e.source === parent) on(e.data);
      }),
  });
} else if (root) {
  root.textContent = "This editor opens a session's files from the Troupe app's Files view, and nowhere else.";
}
