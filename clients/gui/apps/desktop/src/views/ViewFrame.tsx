// A tool's view in a session (troupe #1350): a page the call's server made for its result,
// opened as this person (`view.open`) at an address on the artifacts host, framed in a
// sandbox with no origin of its own, and spoken to by MCP Apps through `ViewBridge`, whose
// messages are taken only from that frame's window.
//
// A tool call the view asks for is put to the person each time, naming the tool, its server
// and the arguments, and runs only on "Run it"; a no answers the view with a refusal and
// nothing runs. No answer stands for the next call.
//
// An artifact's view reads and saves the artifact's shared state through the same bridge
// (troupe #1489), where the session's host offers it, and is read again when the window
// comes back into focus.
//
// The web build frames it. The desktop app's own window frames nothing from another origin,
// so there the call offers the view's page in the browser instead.

import { createContext, useContext, useEffect, useRef, useState } from "react";
import type { JSX } from "react";
import { ViewBridge, errorText, viewCallWords } from "@troupe/client";
import type { ArtifactState, ArtifactStateSaved, Entry, ToolView, ViewCallAsk, ViewCallResult, ViewContext, ViewOpened } from "@troupe/client";
import { shell } from "../shell";

const STAGE = { maxWidth: 1200, maxHeight: 900 };
const FIRST_HEIGHT = 320;

/** The flags the view runs under, the artifacts host's own: never its own origin. */
export const VIEW_SANDBOX = "allow-scripts allow-popups allow-popups-to-escape-sandbox allow-downloads";

/** What a session gives its calls' views: where to open one, and how a call runs. */
export interface ViewHost {
  open: (id: string) => Promise<ViewOpened>;
  call: (call: ViewCallAsk) => Promise<ViewCallResult>;
  /** Whether this person may run the session's tools. */
  canCall: boolean;
  /** An artifact's shared state, read and saved as this person: absent where nothing here reaches the plane. */
  state?: {
    get: (artifact: string) => Promise<ArtifactState>;
    put: (artifact: string, document: unknown, version: number) => Promise<ArtifactStateSaved>;
  };
}

export const ViewHostContext = createContext<ViewHost | null>(null);

function shownTheme(): "light" | "dark" {
  const mode = globalThis.document?.documentElement.getAttribute("data-mode");
  if (mode === "light" || mode === "dark") return mode;
  return globalThis.matchMedia?.("(prefers-color-scheme: light)").matches ? "light" : "dark";
}

function context(): ViewContext {
  let timeZone: string | undefined;
  try {
    timeZone = Intl.DateTimeFormat().resolvedOptions().timeZone;
  } catch {
    timeZone = undefined;
  }
  return { theme: shownTheme(), locale: globalThis.navigator?.language || "en", ...(timeZone ? { timeZone } : {}), stage: STAGE };
}

/** The desktop app's own window, as `main.tsx` tells it, without loading the shell's code. */
export function inTheApp(): boolean {
  return typeof window !== "undefined" && "__TAURI_INTERNALS__" in window;
}

function openOutside(url: string): void {
  const outside = shell()?.openExternal;
  if (outside) void outside(url);
  else globalThis.open?.(url, "_blank", "noopener,noreferrer");
}

type ToolEntry = Extract<Entry, { kind: "tool" }>;
type Asking = { call: ViewCallAsk; answer: (yes: boolean) => void };

/** Under a call's result: its view, shown when asked for, or its page where nothing here frames it. */
export function CallView({ entry }: { entry: ToolEntry }): JSX.Element | null {
  const host = useContext(ViewHostContext);
  const [shown, setShown] = useState(false);
  if (entry.viewError) return <p className="micro muted view-error">{entry.viewError.charAt(0).toUpperCase() + entry.viewError.slice(1)}.</p>;
  const view = entry.view;
  if (!view) return null;
  if (!host || inTheApp()) {
    return (
      <p className="micro view-link">
        <button type="button" className="link" onClick={() => openOutside(view.link)}>
          Open its view in the browser
        </button>
      </p>
    );
  }
  if (!shown) {
    return (
      <p className="micro view-link">
        <button type="button" className="link" onClick={() => setShown(true)}>
          Show its view
        </button>
      </p>
    );
  }
  const input = typeof entry.args === "object" && entry.args !== null && !Array.isArray(entry.args) ? (entry.args as Record<string, unknown>) : undefined;
  const result = typeof entry.content === "string" ? { text: entry.content, isError: entry.ok === false } : undefined;
  return <ViewFrame view={view} host={host} {...(input ? { input } : {})} {...(result ? { result } : {})} />;
}

function ViewFrame({ view, host, input, result }: { view: ToolView; host: ViewHost; input?: Record<string, unknown>; result?: ViewCallResult }): JSX.Element {
  const frame = useRef<HTMLIFrameElement | null>(null);
  const bridge = useRef<ViewBridge | null>(null);
  const now = useRef(host);
  now.current = host;
  const [opened, setOpened] = useState<ViewOpened | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [height, setHeight] = useState(FIRST_HEIGHT);
  const [asking, setAsking] = useState<Asking | null>(null);
  const [said, setSaid] = useState<string | null>(null);

  useEffect(() => {
    let live = true;
    host.open(view.id).then(
      (o) => live && setOpened(o),
      (e: unknown) => live && setError(errorText(e)),
    );
    return () => {
      live = false;
    };
  }, [view.id]);

  useEffect(() => {
    const on = (e: MessageEvent): void => {
      if (e.source !== null && e.source === frame.current?.contentWindow) bridge.current?.receive(e.data);
    };
    // Back in focus, the artifact's state is read again: a save made elsewhere reaches the page.
    const focused = (): void => void bridge.current?.refreshState();
    globalThis.addEventListener("message", on);
    globalThis.addEventListener("focus", focused);
    return () => {
      globalThis.removeEventListener("message", on);
      globalThis.removeEventListener("focus", focused);
      bridge.current?.close();
      bridge.current = null;
    };
  }, []);

  // A bridge for each page the frame loads: a view loaded again starts again.
  const start = (): void => {
    bridge.current?.close();
    if (!opened) return;
    const artifact = opened.artifact;
    const reach = now.current.state;
    bridge.current = new ViewBridge({
      view: { id: opened.id, server: opened.server, tool: opened.tool },
      ...(artifact && reach ? { state: { artifact, get: () => reach.get(artifact), put: (document, version) => reach.put(artifact, document, version) } } : {}),
      context: context(),
      post: (m) => frame.current?.contentWindow?.postMessage(m, "*"),
      ask: (c) =>
        now.current.canCall
          ? new Promise<boolean>((answer) => setAsking({ call: c, answer }))
          : (setSaid("You follow this session: the view's call was not run."), Promise.resolve(false)),
      call: async (c) => {
        const r = await now.current.call(c);
        setSaid(r.isError ? `${c.tool} failed: ${r.text}` : `${c.tool} ran.`);
        return r;
      },
      ...(input ? { input } : {}),
      ...(result ? { result } : {}),
      resize: (s) => s.height !== undefined && setHeight(s.height),
      openLink: openOutside,
      hostVersion: __TROUPE_VERSION__,
    });
  };

  if (error) return <p className="micro muted view-error">The view could not be opened: {error}</p>;
  if (!opened) return <p className="micro muted" role="status">Opening the view…</p>;

  const answer = (yes: boolean): void => {
    asking?.answer(yes);
    setAsking(null);
    if (!yes) setSaid("Not run.");
  };
  const words = asking ? viewCallWords(asking.call) : null;
  return (
    <div className="view-frame">
      <iframe ref={frame} title={opened.title || `${opened.server}'s view`} src={opened.url} sandbox={VIEW_SANDBOX} referrerPolicy="no-referrer" style={{ height }} onLoad={start} />
      {asking && words && (
        <section className="view-call" role="dialog" aria-label="The view asks to run a tool">
          <h3>{words.title}</h3>
          <pre>{words.args}</pre>
          <p className="micro muted">It runs as you, under the session's rules. A view's call is asked every time.</p>
          <div className="answers">
            <button type="button" className="primary" onClick={() => answer(true)}>
              Run it
            </button>
            <button type="button" onClick={() => answer(false)}>
              Don't run
            </button>
          </div>
        </section>
      )}
      {said && (
        <p className="micro muted" role="status">
          {said}
        </p>
      )}
    </div>
  );
}
