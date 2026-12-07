// A tool's view, and an agent's artifact that asks for the bridge, framed in the console
// (troupe #1350). The view is opened as this person (`view.open`) at an address on the
// artifacts host good for a while, framed in a sandbox with no origin of its own, and spoken
// to by MCP Apps through `ViewBridge`: messages are taken only from that frame's window.
//
// A tool call the view asks for is put to the person each time, naming the tool, its server
// and the arguments, and runs only on "Run it": a no answers the view with a refusal and
// nothing runs. There is no answer that stands for the next call. Somebody who follows the
// session is told they cannot run its tools, and the view is answered no.
//
// An artifact's view reads and saves the artifact's shared state through the same bridge
// (troupe #1489), as this person, and is read again when the window comes back into focus,
// so a save made elsewhere meanwhile reaches it.
//
// `#/views/<id>` is a view's own page, the link a call's view carries: it opens the view the
// same way and attaches to its session only once a call is approved.

import { useEffect, useRef, useState } from "react";
import type { JSX } from "react";
import { SessionAttachment, ViewBridge, planeOpener, savedState, stateOf, viewCallWords } from "@troupe/client";
import type { ArtifactState, ViewCallAsk, ViewCallResult, ViewContext, ViewOpened, ViewState } from "@troupe/client";
import { describeError, useConsole } from "../console";
import { Empty } from "./bits";

const STAGE = { maxWidth: 1200, maxHeight: 900 };
const FIRST_HEIGHT = 320;

/** The flags the view runs under, the artifacts host's own: never its own origin. */
export const VIEW_SANDBOX = "allow-scripts allow-popups allow-popups-to-escape-sandbox allow-downloads";

/** Light or dark as this page shows it now. */
function shownTheme(): "light" | "dark" {
  const mode = globalThis.document?.documentElement.getAttribute("data-mode");
  if (mode === "light" || mode === "dark") return mode;
  return globalThis.matchMedia?.("(prefers-color-scheme: light)").matches ? "light" : "dark";
}

function context(): ViewContext {
  const locale = globalThis.navigator?.language || "en";
  let timeZone: string | undefined;
  try {
    timeZone = Intl.DateTimeFormat().resolvedOptions().timeZone;
  } catch {
    timeZone = undefined;
  }
  return { theme: shownTheme(), locale, ...(timeZone ? { timeZone } : {}), stage: STAGE };
}

type Asking = { call: ViewCallAsk; answer: (yes: boolean) => void };

export interface ViewFrameProps {
  open: () => Promise<ViewOpened>;
  call: (call: ViewCallAsk) => Promise<ViewCallResult>;
  /** Whether this person may run the session's tools; a follower is told they may not. */
  canCall: boolean;
  input?: Record<string, unknown>;
  result?: ViewCallResult;
}

/** One view, framed, with the person's answer to each call it asks for. */
export function ViewFrame({ open, call, canCall, input, result }: ViewFrameProps): JSX.Element {
  const { auth } = useConsole();
  const frame = useRef<HTMLIFrameElement | null>(null);
  const bridge = useRef<ViewBridge | null>(null);
  const [opened, setOpened] = useState<ViewOpened | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [height, setHeight] = useState(FIRST_HEIGHT);
  const [asking, setAsking] = useState<Asking | null>(null);
  const [said, setSaid] = useState<string | null>(null);
  // What a call goes through, as the page has it now, for a bridge made at an earlier load.
  const now = useRef({ call, canCall });
  now.current = { call, canCall };

  useEffect(() => {
    let live = true;
    open().then(
      (o) => live && setOpened(o),
      (e: unknown) => live && setError(describeError(e)),
    );
    return () => {
      live = false;
    };
  }, []);

  // A bridge for each page the frame loads: a view loaded again starts again.
  const start = (): void => {
    bridge.current?.close();
    if (!opened) return;
    const artifact = opened.artifact;
    const state: ViewState | null = artifact
      ? {
          artifact,
          get: async () => stateOf(await auth.rpc<unknown>("artifact.state.get", { artifact })),
          put: (document, version) => savedState(auth.rpc<ArtifactState>("artifact.state.put", { artifact, document, version })),
        }
      : null;
    bridge.current = new ViewBridge({
      view: { id: opened.id, server: opened.server, tool: opened.tool },
      ...(state ? { state } : {}),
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
      openLink: (url) => void globalThis.open?.(url, "_blank", "noopener,noreferrer"),
      hostVersion: __TROUPE_VERSION__,
    });
  };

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

  if (error) return <Empty title="The view could not be opened">{error}</Empty>;
  if (!opened) return <p className="meta" role="status">Opening the view…</p>;

  const answer = (yes: boolean): void => {
    asking?.answer(yes);
    setAsking(null);
    if (!yes) setSaid("Not run.");
  };
  const words = asking ? viewCallWords(asking.call) : null;
  return (
    <div className="view-frame">
      <iframe
        ref={frame}
        title={opened.title || `${opened.server}'s view`}
        src={opened.url}
        sandbox={VIEW_SANDBOX}
        referrerPolicy="no-referrer"
        style={{ height }}
        onLoad={start}
      />
      {asking && words && (
        <section className="approval view-call" role="dialog" aria-label="The view asks to run a tool">
          <h3>{words.title}</h3>
          <pre className="mono">{words.args}</pre>
          <p className="also">It runs as you, under the session's rules. A view's call is asked every time.</p>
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
        <p className="meta" role="status">
          {said}
        </p>
      )}
      <p className="meta">
        <a href={opened.link} target="_blank" rel="noreferrer">
          Its own page
        </a>
      </p>
    </div>
  );
}

/** A call's view in a transcript: shown when asked for, so a long session opens none it is not asked to. */
export function CallView({ open, call, canCall, input, result }: ViewFrameProps): JSX.Element {
  const [shown, setShown] = useState(false);
  return shown ? (
    <ViewFrame open={open} call={call} canCall={canCall} {...(input ? { input } : {})} {...(result ? { result } : {})} />
  ) : (
    <button type="button" className="link" onClick={() => setShown(true)}>
      Show its view
    </button>
  );
}

/** `#/views/<id>`: a view on its own page, its session attached once a call is approved. */
export function ViewPage({ id }: { id: string }): JSX.Element {
  const { auth } = useConsole();
  const attached = useRef<Promise<SessionAttachment> | null>(null);
  const session = useRef<string | null>(null);

  useEffect(
    () => () => {
      void attached.current?.then((a) => a.close()).catch(() => undefined);
    },
    [],
  );

  const open = async (): Promise<ViewOpened> => {
    const o = await auth.rpc<ViewOpened>("view.open", { id });
    session.current = o.session_id;
    return o;
  };
  const call = async (c: ViewCallAsk): Promise<ViewCallResult> => {
    const sid = session.current;
    if (!sid) throw new Error("the view's session is not known yet");
    attached.current ??= SessionAttachment.open({
      sessionId: sid,
      mode: "activate",
      ...planeOpener(auth, sid, false),
      clientInfo: { name: "troupe-console", version: __TROUPE_VERSION__ },
    });
    return (await attached.current).view.viewCall(c);
  };

  return (
    <div className="page view-page">
      <p className="meta where">
        <span className="mono">{id}</span>
      </p>
      <ViewFrame open={open} call={call} canCall />
    </div>
  );
}
