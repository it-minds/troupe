// A test call of one of a profile's MCP tools, as the profile (troupe #1378): a platform admin
// picks one of the servers its pods load and one of that server's tools, fills the arguments
// in a form built from the tool's input schema, and a pod of the profile calls it as its
// sessions would (`admin.mcp.call`). Each step is listed with its time and outcome, a failure
// stops the list at its step, and the raw result is shown and kept nowhere. A tool the server
// does not mark read-only is called only once its name is typed, as destructive pages ask.

import { useState } from "react";
import type { JSX } from "react";
import type { McpCall, McpCallStep, McpCallTool } from "@troupe/client";
import { describeError, show, useConsole } from "../console";
import { Empty, Field, Region, Status } from "./bits";
import type { StatusKind } from "./bits";

const STEP_WORDS: Record<McpCallStep["name"], string> = {
  credential: "The credential",
  connection: "The connection",
  discovery: "Discovery (tools/list)",
  call: "The call (tools/call)",
};

const OUTCOME: Record<McpCallStep["outcome"], { kind: StatusKind; glyph: string; word: string }> = {
  ok: { kind: "running", glyph: "●", word: "ok" },
  failed: { kind: "denied", glyph: "✕", word: "failed" },
  skipped: { kind: "muted", glyph: "–", word: "skipped" },
};

type Schema = { type?: unknown; properties?: Record<string, Record<string, unknown>>; required?: unknown };

/** The form's fields from a tool's input schema: each property with its type, and whether it is required. */
/** What the list says of a tool on hover: its title or summary, and its standing. */
export function aboutTool(t: { title?: string | null; summary?: string | null; read_only: boolean; allowed: boolean }): string | undefined {
  const parts = [t.title || t.summary || null, t.read_only ? null : "Not marked read-only.", t.allowed ? null : "The toolkit leaves it out."].filter(
    (x): x is string => typeof x === "string" && x !== "",
  );
  return parts.length === 0 ? undefined : parts.join(" ");
}

export function fieldsOf(schema: Record<string, unknown>): Array<{ name: string; type: string; required: boolean; description: string | null }> {
  const s = schema as Schema;
  const required = Array.isArray(s.required) ? (s.required as string[]) : [];
  return Object.entries(s.properties ?? {}).map(([name, p]) => ({
    name,
    type: typeof p["type"] === "string" ? p["type"] : "json",
    required: required.includes(name),
    description: typeof p["description"] === "string" ? p["description"] : null,
  }));
}

/** The arguments the form's values make, or the first field whose value is not its type. */
export function argumentsOf(schema: Record<string, unknown>, values: Record<string, string>): { arguments: Record<string, unknown> } | { field: string; problem: string } {
  const out: Record<string, unknown> = {};
  for (const f of fieldsOf(schema)) {
    const raw = (values[f.name] ?? "").trim();
    if (raw === "") {
      if (f.required) return { field: f.name, problem: `${f.name} is required` };
      continue;
    }
    if (f.type === "string") out[f.name] = values[f.name];
    else if (f.type === "integer" || f.type === "number") {
      const n = Number(raw);
      if (!Number.isFinite(n) || (f.type === "integer" && !Number.isInteger(n))) return { field: f.name, problem: `${f.name} is ${f.type === "integer" ? "a whole number" : "a number"}` };
      out[f.name] = n;
    } else if (f.type === "boolean") out[f.name] = raw === "true";
    else {
      try {
        out[f.name] = JSON.parse(raw);
      } catch {
        return { field: f.name, problem: `${f.name} is JSON` };
      }
    }
  }
  return { arguments: out };
}

function ms(n: number): string {
  // A non-breaking space, so a narrow column keeps the number and its unit together.
  return n >= 1000 ? `${(n / 1000).toFixed(1)}\u00a0s` : `${n}\u00a0ms`;
}

/** What a step found, in a line: why it failed or was skipped, or what it saw. */
function stepLine(step: McpCallStep): string {
  const d = step.detail;
  if (typeof d["error"] === "string") return d["error"];
  if (typeof d["reason"] === "string") return d["reason"];
  switch (step.name) {
    case "credential":
      return d["mode"] === "client_credentials" ? "The profile's own identity: a token came from the identity provider." : `Mode ${show(d["mode"])}: the credential ${d["credential_ref"] ? `from ${show(d["credential_ref"])}` : "is none"}.`;
    case "connection":
      return `${show(d["url"])} answered initialize${d["server_info"] ? ` as ${show((d["server_info"] as Record<string, unknown>)["name"])}` : ""}.`;
    case "discovery":
      return `It offers ${Array.isArray(d["tools"]) ? d["tools"].length : 0} tools.`;
    default:
      return "The tool answered.";
  }
}

function Requests({ requests }: { requests: unknown }): JSX.Element | null {
  if (!Array.isArray(requests) || requests.length === 0) return null;
  return (
    <div className="scroll">
      <table>
        <thead>
          <tr>
            <th>Request</th>
            <th className="num">Status</th>
            <th className="num">Took</th>
            <th>Headers sent, the credential's left out</th>
          </tr>
        </thead>
        <tbody>
          {(requests as Array<Record<string, unknown>>).map((r, i) => (
            <tr key={i}>
              <td className="mono">{show(r["method"])}</td>
              <td className="num">{r["error"] ? show(r["error"]) : show(r["status"])}</td>
              <td className="num">{typeof r["duration_ms"] === "number" ? ms(r["duration_ms"]) : "—"}</td>
              <td className="mono">
                {Object.entries((r["headers"] ?? {}) as Record<string, unknown>)
                  .map(([k, v]) => `${k}: ${show(v)}`)
                  .join("; ")}
              </td>
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
}

function StepDetail({ step }: { step: McpCallStep }): JSX.Element {
  const d = step.detail;
  const token = d["token"] as Record<string, unknown> | undefined;
  const egress = d["egress"] as { host: string; allowed: boolean } | undefined;
  const tools = (Array.isArray(d["tools"]) ? d["tools"] : []) as McpCallTool[];
  return (
    <>
      {token && (
        <p className="hint">
          {token["kind"] === "opaque"
            ? "The token is opaque: its claims are the identity provider's to read. It is never shown."
            : `Its claims: subject ${show(token["sub"])}, audience ${show(token["aud"])}, ${token["roles"] ? `roles ${show(token["roles"])}` : `scopes ${show(token["scp"] ?? token["scope"])}`}, expires ${show(token["exp"])}. The token itself is never shown.`}
        </p>
      )}
      {typeof d["acting_for"] === "string" && (
        <p className="hint">
          No assertion of who the turn is for went with it: a test call has no person or team behind it, so the server answers it as the system alone. A session's call names the person whose input started its turn.
        </p>
      )}
      {egress && <p className="hint">{egress.allowed ? `The cluster's egress policy lets a pod reach ${egress.host}.` : `The cluster's egress policy does not let a pod reach ${egress.host}.`}</p>}
      {Array.isArray(d["addresses"]) && <p className="hint">Resolved from the pod to {show(d["addresses"])}.</p>}
      {tools.length > 0 && (
        <p className="hint">
          {tools.map((t) => `${t.name}${t.read_only ? "" : " (may change something)"}${t.allowed ? "" : " (left out by the toolkit)"}`).join(", ")}
        </p>
      )}
      {d["request"] !== undefined && (
        <pre className="manifest mono" aria-label="The request">
          {JSON.stringify({ jsonrpc: "2.0", ...(d["request"] as Record<string, unknown>) }, null, 2)}
        </pre>
      )}
      {d["error_object"] !== undefined && <pre className="manifest mono">{JSON.stringify(d["error_object"], null, 2)}</pre>}
      <Requests requests={d["requests"]} />
    </>
  );
}

function Steps({ answer }: { answer: McpCall }): JSX.Element {
  return (
    <ol className="plain checks" aria-label="Each step of the call">
      {answer.steps.map((s) => {
        const o = OUTCOME[s.outcome];
        return (
          <li key={s.name}>
            <Status kind={o.kind} glyph={o.glyph}>
              {STEP_WORDS[s.name]} · {o.word}
            </Status>{" "}
            <span className="hint">{ms(s.duration_ms)}</span> <span>{stepLine(s)}</span>
            <StepDetail step={s} />
          </li>
        );
      })}
    </ol>
  );
}

function Answer({ answer }: { answer: McpCall }): JSX.Element {
  if (answer.outcome === "no_pod" || answer.outcome === "not_called") return <Empty title={answer.outcome === "no_pod" ? "No pod to call from" : "Not called"}>{answer.reason}</Empty>;
  const stopped = answer.outcome === "failed" ? `It stopped at ${STEP_WORDS[answer.stopped_at as McpCallStep["name"]]?.toLowerCase() ?? answer.stopped_at}.` : null;
  return (
    <>
      <p className="note">
        {answer.outcome === "person" ? `${answer.server} is called as the person who runs the session, so it is not called from here.` : `Called from ${answer.pod ?? "a pod"} as ${answer.profile}.`} {stopped}
      </p>
      <Steps answer={answer} />
      {answer.result !== undefined && answer.result !== null && (
        <>
          <Region>The raw result</Region>
          <pre className="manifest mono" aria-label="The raw result">
            {JSON.stringify(answer.result, null, 2)}
          </pre>
        </>
      )}
    </>
  );
}

/**
 * `tool` is the one to choose once the first server's tools are listed, where the form was
 * opened for a tool already picked (a session sheet's Test a call): the listing is still a
 * press away, since it is a call to a pod and recorded.
 */
export function ToolCall({ profile, servers, tool: picked }: { profile: string; servers: string[]; tool?: string }): JSX.Element {
  const { admin } = useConsole();
  const [server, setServer] = useState(servers[0] ?? "");
  const [tools, setTools] = useState<McpCallTool[] | null>(null);
  const [tool, setTool] = useState("");
  const [values, setValues] = useState<Record<string, string>>({});
  const [typed, setTyped] = useState("");
  const [answer, setAnswer] = useState<McpCall | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<unknown>(null);

  if (servers.length === 0) return <Empty title="No MCP server">Its pods load none, so there is no tool to call.</Empty>;

  const chosen = tools?.find((t) => t.name === tool) ?? null;
  const schema = chosen?.input_schema ?? {};
  const built = chosen ? argumentsOf(schema, values) : null;
  const writes = chosen !== null && !chosen.read_only;
  const blocked = busy || !chosen || (built !== null && "field" in built) || (writes && typed !== chosen.name);

  const ask = (params: Parameters<typeof admin.mcpCall>[0], then: (a: McpCall) => void) => {
    setBusy(true);
    setError(null);
    setAnswer(null);
    admin.mcpCall(params).then(
      (a) => {
        setBusy(false);
        setAnswer(a);
        then(a);
      },
      (e: unknown) => {
        setBusy(false);
        setError(e);
      },
    );
  };

  const discover = () => {
    setTools(null);
    setTool("");
    ask({ profile, server }, (a) => {
      const found = a.steps.find((s) => s.name === "discovery" && s.outcome === "ok");
      const listed = found ? ((found.detail["tools"] ?? []) as McpCallTool[]) : null;
      setTools(listed);
      if (picked && server === servers[0] && listed?.some((t) => t.name === picked)) setTool(picked);
    });
  };

  return (
    <section aria-label="Call a tool">
      <p className="note">
        A pod of {profile} calls the tool as {profile}, with the network, egress and identity its sessions have, and says each step. The answer is shown here and kept nowhere; the audit
        records who called which tool and how it went, never the arguments or the answer.
      </p>
      <Field label="Server">
          {(p) => (
            <select
              {...p}
              value={server}
              disabled={busy}
              onChange={(e) => {
                setServer(e.target.value);
                setTools(null);
                setTool("");
                setAnswer(null);
              }}
            >
              {servers.map((s) => (
                <option key={s} value={s}>
                  {s}
                </option>
              ))}
            </select>
        )}
      </Field>
      <div className="actions">
        <button type="button" onClick={discover} disabled={busy || server === ""}>
          {busy && tools === null ? "Asking its tools…" : `List ${server}'s tools`}
        </button>
      </div>
      {tools && (
        <>
          <Field label="Tool" hint={tools.length === 0 ? `${server} offers none.` : undefined}>
            {(p) => (
              <select
                {...p}
                value={tool}
                disabled={busy}
                onChange={(e) => {
                  setTool(e.target.value);
                  setValues({});
                  setTyped("");
                }}
              >
                <option value="">Choose one</option>
                {/* The name alone, so the rows line up and nothing below moves as one is chosen;
                    what the server says of the tool, and its standing, on hover. */}
                {tools.map((t) => (
                  <option key={t.name} value={t.name} title={aboutTool(t)}>
                    {t.name}
                  </option>
                ))}
              </select>
            )}
          </Field>
          {chosen && (
            <>
              {fieldsOf(schema).length === 0 && <p className="hint">{chosen.name} takes no arguments.</p>}
              {fieldsOf(schema).map((f) => (
                <Field
                  key={f.name}
                  label={`${f.name}${f.required ? "" : " (optional)"}`}
                  hint={[f.description, f.type === "json" || f.type === "object" || f.type === "array" ? "As JSON." : null].filter(Boolean).join(" ") || undefined}
                  error={built && "field" in built && built.field === f.name && (values[f.name] ?? "") !== "" ? built.problem : null}
                >
                  {(p) =>
                    f.type === "boolean" ? (
                      <select {...p} value={values[f.name] ?? ""} onChange={(e) => setValues({ ...values, [f.name]: e.target.value })}>
                        <option value="">{f.required ? "Choose" : "Not sent"}</option>
                        <option value="true">true</option>
                        <option value="false">false</option>
                      </select>
                    ) : (
                      <input {...p} value={values[f.name] ?? ""} onChange={(e) => setValues({ ...values, [f.name]: e.target.value })} spellCheck={false} />
                    )
                  }
                </Field>
              ))}
              {writes && (
                <div className="type-to-confirm">
                  <p className="note">{server} does not mark {chosen.name} read-only, so the call may change something there.</p>
                  <Field
                    label={
                      <>
                        Type <code>{chosen.name}</code> to call it
                      </>
                    }
                  >
                    {(p) => <input {...p} value={typed} onChange={(e) => setTyped(e.target.value)} autoComplete="off" spellCheck={false} />}
                  </Field>
                </div>
              )}
              <div className="actions">
                <button
                  type="button"
                  className="primary"
                  disabled={blocked}
                  onClick={() => {
                    if (built && "arguments" in built) ask({ profile, server, tool: chosen.name, arguments: built.arguments, ...(writes ? { confirm: typed } : {}) }, () => {});
                  }}
                >
                  {busy ? "Calling…" : `Call ${chosen.name}`}
                </button>
                <span className="hint">{built && "field" in built ? `${built.problem}.` : writes && typed !== chosen.name ? "Type its name exactly as shown." : `As ${profile}, from one of its pods.`}</span>
              </div>
            </>
          )}
        </>
      )}
      {error !== null && (
        <p className="field-error" role="alert">
          {describeError(error)}
        </p>
      )}
      {answer && <Answer answer={answer} />}
    </section>
  );
}
