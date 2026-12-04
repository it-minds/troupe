// A tool's view, and an artifact that asks for the bridge, spoken to by MCP Apps
// (troupe #1350): JSON-RPC 2.0 over postMessage between the page that shows the view and
// the view's frame. The page is the host; this is its half, with no DOM of its own, so a
// client wires the frame's messages in and the frame's `postMessage` out. The frame is
// sandboxed without its own origin, so its messages are told apart by their source, the
// frame's window, and sent to it with the target `*`: nothing else holds that window.
//
// The host answers `ui/initialize` with the person's theme, locale and display mode, hands
// the view the call's input and result once it says it is ready, and relays a `tools/call`
// to the session only after the person said yes to that call. Every call is asked; no
// answer stands for the next one.

/** The MCP Apps version this host speaks. */
export const MCP_APPS_VERSION = "2026-01-26";

/** What a `tool_call_completed` carries about the call's view. */
export interface ToolView {
  id: string;
  server: string;
  /** The console's page for it. */
  link: string;
  /** What the host will not let it load, in the artifact host's words. */
  blocked: unknown[];
}

/** `view.open`'s answer: where to frame it, for how long, and what it is. */
export interface ViewOpened {
  id: string;
  kind: "server" | "artifact";
  server: string;
  tool: string | null;
  call_id: string | null;
  title: string | null;
  session_id: string;
  /** The address to frame, on the artifact host, good for `expires_in` seconds. */
  url: string;
  link: string;
  blocked: unknown[];
  expires_in: number;
}

/** A call a view asked for, as the person is asked about it and the session runs it. */
export interface ViewCallAsk {
  view: string;
  server: string;
  tool: string;
  arguments: Record<string, unknown>;
}

/** What a call answered: its text, and whether it failed. */
export interface ViewCallResult {
  text: string;
  isError: boolean;
}

/** What the host says about itself and the person's surroundings. */
export interface ViewContext {
  theme: "light" | "dark";
  locale: string;
  timeZone?: string;
  /** The stage the view sits in: no size it asks for is larger. */
  stage: { maxWidth: number; maxHeight: number };
}

export interface ViewBridgeOptions {
  view: Pick<ViewOpened, "id" | "server" | "tool">;
  context: ViewContext;
  /** Send a message to the view's frame. */
  post: (message: unknown) => void;
  /** The person's answer to one call: true runs it. */
  ask: (call: ViewCallAsk) => Promise<boolean>;
  /** Run a call the person approved. */
  call: (call: ViewCallAsk) => Promise<ViewCallResult>;
  /** The call that made it, for a server's view: handed over once the view is ready. */
  input?: Record<string, unknown>;
  result?: ViewCallResult;
  /** A size the view asked for, already kept within the stage. */
  resize?: (size: { width?: number; height?: number }) => void;
  /** Open a link the view asked to open; without it the host refuses. */
  openLink?: (url: string) => void;
  hostVersion?: string;
}

const DECLINED = -32001;
const NOT_OFFERED = -32601;
const BAD_PARAMS = -32602;
const FAILED = -32603;

type Message = { jsonrpc?: string; id?: string | number; method?: string; params?: Record<string, unknown> };

/** The sentence a view is answered with when the person said no. */
export const VIEW_CALL_DECLINED = "The person declined this call.";

/** How a call is put to the person: the tool, by its server, and the arguments it would run with. */
export function viewCallWords(call: ViewCallAsk): { title: string; args: string } {
  const args = Object.keys(call.arguments).length === 0 ? "no arguments" : JSON.stringify(call.arguments, null, 2);
  return { title: `The view asks to run ${call.server}'s ${call.tool}`, args };
}

/** The host's half of one view's bridge. Feed it each message from the frame with `receive`. */
export class ViewBridge {
  private ready = false;
  private closed = false;
  private asking: Promise<unknown> = Promise.resolve();

  constructor(private readonly opts: ViewBridgeOptions) {}

  /** Whether the view said `ui/notifications/initialized`. */
  get initialized(): boolean {
    return this.ready;
  }

  /** One message from the view's frame; the caller has checked it came from that frame. */
  receive(data: unknown): void {
    if (this.closed || typeof data !== "object" || data === null) return;
    const m = data as Message;
    if (m.jsonrpc !== "2.0" || typeof m.method !== "string") return;
    const params = (m.params ?? {}) as Record<string, unknown>;
    if (m.id === undefined) return this.notified(m.method, params);
    void this.request(m.id, m.method, params);
  }

  /** The person's theme or locale changed: said to a view that is ready. */
  setContext(context: ViewContext): void {
    this.opts.context = context;
    if (this.ready) this.notify("ui/notifications/host-context-changed", this.hostContext());
  }

  /** The frame is going: the view is told, and nothing more is relayed. */
  close(): void {
    if (this.ready && !this.closed) this.opts.post({ jsonrpc: "2.0", id: "teardown", method: "ui/resource-teardown", params: {} });
    this.closed = true;
  }

  private notified(method: string, params: Record<string, unknown>): void {
    if (method === "ui/notifications/initialized") {
      if (this.ready) return;
      this.ready = true;
      if (this.opts.input) this.notify("ui/notifications/tool-input", { arguments: this.opts.input });
      if (this.opts.result) this.notify("ui/notifications/tool-result", resultOf(this.opts.result));
    } else if (method === "ui/notifications/size-changed") {
      this.opts.resize?.(this.within(params));
    }
  }

  private async request(id: string | number, method: string, params: Record<string, unknown>): Promise<void> {
    switch (method) {
      case "ui/initialize":
        return this.answer(id, {
          protocolVersion: MCP_APPS_VERSION,
          hostInfo: { name: "troupe", version: this.opts.hostVersion ?? "0" },
          hostCapabilities: { serverTools: {}, ...(this.opts.openLink ? { openLinks: {} } : {}) },
          hostContext: this.hostContext(),
        });
      case "ping":
        return this.answer(id, {});
      case "ui/request-display-mode":
        return this.answer(id, { mode: "inline" });
      case "ui/open-link": {
        const url = typeof params["url"] === "string" ? params["url"] : "";
        if (!this.opts.openLink) return this.fail(id, NOT_OFFERED, "This host opens no links for a view.");
        if (!/^https?:\/\//i.test(url)) return this.fail(id, BAD_PARAMS, "A link is an http or https address.");
        this.opts.openLink(url);
        return this.answer(id, {});
      }
      case "tools/call":
        return this.toolCall(id, params);
      default:
        return this.fail(id, NOT_OFFERED, `This host does not offer ${method}.`);
    }
  }

  // One call at a time: a second waits for the person's answer to the first.
  private toolCall(id: string | number, params: Record<string, unknown>): Promise<void> {
    const name = typeof params["name"] === "string" ? params["name"] : "";
    const args = params["arguments"];
    if (name === "") return Promise.resolve(this.fail(id, BAD_PARAMS, "tools/call names a tool."));
    if (args !== undefined && (typeof args !== "object" || args === null || Array.isArray(args))) {
      return Promise.resolve(this.fail(id, BAD_PARAMS, "A tool's arguments are an object."));
    }
    const call: ViewCallAsk = { view: this.opts.view.id, server: this.opts.view.server, tool: name, arguments: (args ?? {}) as Record<string, unknown> };
    const turn = this.asking.then(async () => {
      if (this.closed) return;
      const yes = await this.opts.ask(call).catch(() => false);
      if (!yes) return this.fail(id, DECLINED, VIEW_CALL_DECLINED);
      try {
        this.answer(id, resultOf(await this.opts.call(call)));
      } catch (e) {
        this.fail(id, FAILED, e instanceof Error ? e.message : String(e));
      }
    });
    this.asking = turn;
    return turn;
  }

  private hostContext(): Record<string, unknown> {
    const { theme, locale, timeZone, stage } = this.opts.context;
    return {
      theme,
      locale,
      ...(timeZone ? { timeZone } : {}),
      displayMode: "inline",
      availableDisplayModes: ["inline"],
      containerDimensions: { maxWidth: stage.maxWidth, maxHeight: stage.maxHeight },
      platform: "web",
      ...(this.opts.view.tool ? { toolInfo: { tool: { name: this.opts.view.tool } } } : {}),
    };
  }

  private within(params: Record<string, unknown>): { width?: number; height?: number } {
    const { maxWidth, maxHeight } = this.opts.context.stage;
    const size: { width?: number; height?: number } = {};
    const w = params["width"];
    const h = params["height"];
    if (typeof w === "number" && w > 0) size.width = Math.min(Math.ceil(w), maxWidth);
    if (typeof h === "number" && h > 0) size.height = Math.min(Math.ceil(h), maxHeight);
    return size;
  }

  private notify(method: string, params: unknown): void {
    if (!this.closed) this.opts.post({ jsonrpc: "2.0", method, params });
  }

  private answer(id: string | number, result: unknown): void {
    if (!this.closed) this.opts.post({ jsonrpc: "2.0", id, result });
  }

  private fail(id: string | number, code: number, message: string): void {
    if (!this.closed) this.opts.post({ jsonrpc: "2.0", id, error: { code, message } });
  }
}

function resultOf(r: ViewCallResult): { content: Array<{ type: "text"; text: string }>; isError: boolean } {
  return { content: [{ type: "text", text: r.text }], isError: r.isError };
}

/** A `tool_call_completed`'s view, where it names one. */
export function toolViewOf(v: unknown): ToolView | undefined {
  if (typeof v !== "object" || v === null) return undefined;
  const o = v as Record<string, unknown>;
  if (typeof o["id"] !== "string" || typeof o["link"] !== "string") return undefined;
  return { id: o["id"], server: typeof o["server"] === "string" ? o["server"] : "", link: o["link"], blocked: Array.isArray(o["blocked"]) ? o["blocked"] : [] };
}

/** A view's id from a console link, `#/views/<id>`. */
export function viewIdOfLink(link: string): string | null {
  const m = /#\/views\/(vw_[A-Za-z0-9_-]+)$/.exec(link);
  return m ? m[1]! : null;
}
