// Step 7: what was set up, in a few lines, and the first session — started by the
// daemon in the chosen directory with a prompt suited to it. A plane's first run ends
// on the sign-in screen instead, since signing in is not the daemon's to do; with the
// plane's address given, that screen signs in to it without asking for it again. Both
// end with a way to the documentation, so the first run never leaves someone guessing.

import { useState } from "react";
import type { JSX } from "react";
import { setupKinds } from "@troupe/client";
import type { SetupKind } from "@troupe/client";
import { openDocs, useDocsOf } from "../docs";
import { Actions, StepFrame } from "./Step";
import type { StepProps } from "./Step";

/** The way to the documentation: the plane's own where the first run named one, the public site otherwise. */
function DocsLink({ url }: { url: string | null }): JSX.Element | null {
  if (!url) return null;
  return (
    <p className="micro">
      Everything else, from configuration to running Troupe for a team, is in{" "}
      <button type="button" className="link" onClick={() => openDocs(url)}>
        the documentation
      </button>
      .
    </p>
  );
}

/** A provider as the card the person pressed named it: a gateway is not "openai" to them. */
function providerWords(provider: Record<string, unknown> | undefined, kinds: readonly SetupKind[]): string {
  if (provider?.["reuse"] === "opencode") return "opencode's providers, copied in";
  if (provider?.["reuse"] === "config") return "the config.yaml that was already here";
  const kind = kinds.find((k) => k.id === provider?.["kind"]);
  const name = kind?.label ?? String(provider?.["provider"] ?? "");
  return provider?.["base_url"] ? `${name} at ${String(provider["base_url"])}` : name;
}

export function Finish({ flow, busy, error, onAnswer, onBack }: StepProps): JSX.Element {
  const plane = flow.answers.where?.["choice"] === "plane";
  const planeUrl = plane ? ((flow.answers.where?.["plane_url"] as string | null) ?? null) : null;
  const docs = useDocsOf(planeUrl);
  const [prompt, setPrompt] = useState<string>(flow.suggested_prompt ?? "");
  const provider = flow.answers.provider;
  const models = flow.answers.models;
  const workspace = flow.answers.workspace;
  const key = flow.answers.key;

  if (plane) {
    const url = (flow.answers.where?.["plane_url"] as string | null) ?? null;
    return (
      <StepFrame
        flow={flow}
        title="Sign in next"
        lede={
          url
            ? "Nothing is written on this computer for a plane: your organisation's Troupe provides the models and runs the sessions. Finishing here signs you in to it."
            : "Nothing is written on this computer for a plane: your organisation's Troupe provides the models and runs the sessions. Finishing here takes you to the sign-in screen."
        }
        error={error}
      >
        <dl className="facts wide">
          <dt>Plane</dt>
          <dd className="mono micro">{url ?? "the address the sign-in screen asks for"}</dd>
        </dl>
        <DocsLink url={docs} />
        <Actions busy={busy} next="Finish and sign in" busyLabel="Finishing…" onBack={onBack} onNext={() => onAnswer({})} />
      </StepFrame>
    );
  }

  return (
    <StepFrame
      flow={flow}
      title="Ready"
      lede="Everything below is saved. The first session starts in your project with the prompt you give it; change the prompt, or leave it."
      error={error}
    >
      <dl className="facts wide">
        <dt>Provider</dt>
        <dd>{providerWords(provider, setupKinds(flow))}</dd>
        {models && (
          <>
            <dt>Models</dt>
            <dd className="mono micro">
              {String(models["default"])}
              {models["cheap"] && models["cheap"] !== models["default"] ? ` · ${String(models["cheap"])} for small work` : ""}
            </dd>
          </>
        )}
        {key && (
          <>
            <dt>Key</dt>
            <dd>
              {key["source"] === "env"
                ? `read from ${String(key["var"])}`
                : key["source"] === "typed"
                  ? `saved in ${flow.key_storage.path}`
                  : "none; the gateway wants none"}
            </dd>
          </>
        )}
        <dt>Project</dt>
        <dd className="mono micro">{String(workspace?.["workspace"] ?? "")}</dd>
        <dt>Approvals</dt>
        <dd>{workspace?.["approvals"] === "auto" ? "every call runs without asking" : "the agent asks before it writes or runs anything"}</dd>
        {flow.answers.daemon && (
          <>
            <dt>Daemon</dt>
            <dd>{flow.answers.daemon["at_login"] === true ? "starts when you log in" : "starts when an app needs it"}</dd>
          </>
        )}
      </dl>

      <label>
        What to ask first
        <textarea value={prompt} onChange={(e) => setPrompt(e.target.value)} rows={3} aria-label="What to ask first" />
      </label>

      <DocsLink url={docs} />

      <Actions
        busy={busy}
        next="Start the first session"
        busyLabel="Starting…"
        onBack={onBack}
        onNext={() => onAnswer({ start: true, ...(prompt.trim() ? { prompt: prompt.trim() } : {}) })}
        aside={
          <button type="button" className="link" onClick={() => onAnswer({ start: false })} disabled={busy}>
            Finish without starting one
          </button>
        }
      />
    </StepFrame>
  );
}
