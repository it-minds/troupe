// `session.effort.get` and `session.effort.set` as a daemon and a pod answer them
// (PROTOCOL.md §6): the choice is the session's, the answer is the acknowledgement, and the
// `session_effort_changed` event is the effect. A test sets `model` for another model, a
// ceiling or a refusal.

export const EFFORTS = ["none", "minimal", "low", "medium", "high", "xhigh", "max"];

export interface FakeEffortModel {
  name: string;
  /** Whether the model reasons at all. */
  reasons: boolean;
  takesTemperature: boolean;
  /** The ceiling, and whose it is; null for none. */
  limit: string | null;
  limitSource: "organisation" | "session" | null;
}

export const EFFORT_MODEL: FakeEffortModel = { name: "claude-opus-5-6", reasons: true, takesTemperature: false, limit: null, limitSource: null };

export interface FakeEffortChoice {
  effort: string | null;
  temperature: number | null;
}

interface Logged {
  log: { append(type: string, data: Record<string, unknown>, actor?: { kind: "user"; subject: string }): unknown };
}

const choices = new WeakMap<object, FakeEffortChoice>();
export const effortOf = (session: object): FakeEffortChoice => choices.get(session) ?? { effort: null, temperature: null };

export function effortView(session: object, model: FakeEffortModel): Record<string, unknown> {
  const { effort, temperature } = effortOf(session);
  const most = model.limit === null ? EFFORTS.length - 1 : EFFORTS.indexOf(model.limit);
  const held = effort !== null && EFFORTS.indexOf(effort) > most ? model.limit : effort;
  return {
    model: model.name,
    effort: {
      chosen: effort,
      value: held,
      source: effort === null ? null : "session",
      takes: model.reasons,
      limit: model.limit,
      limit_source: model.limitSource,
      choices: model.reasons ? EFFORTS.slice(0, most + 1) : [],
    },
    temperature: {
      chosen: temperature,
      value: model.takesTemperature ? temperature : null,
      takes: model.takesTemperature,
      ...(model.takesTemperature ? {} : { why: `${model.name} takes no temperature.` }),
    },
  };
}

/** The set, checked and logged; a refusal is the error to answer with. */
export function setFakeEffort(
  session: Logged & object,
  params: Record<string, unknown>,
  model: FakeEffortModel,
  subject: string,
): { code: number; message: string; data: Record<string, unknown> } | null {
  const next = { ...effortOf(session) };
  if ("effort" in params) {
    const effort = params["effort"] as string | null;
    if (effort !== null && !EFFORTS.includes(effort)) {
      return { code: -32602, message: "invalid_params", data: { field: "effort", reason: `The reasoning effort is one of ${EFFORTS.join(", ")}.` } };
    }
    if (effort !== null && effort !== "none" && !model.reasons) {
      return { code: -32006, message: "conflict", data: { reason: `${model.name} does not reason, so it takes no reasoning effort.` } };
    }
    if (effort !== null && model.limit !== null && EFFORTS.indexOf(effort) > EFFORTS.indexOf(model.limit)) {
      const who = model.limitSource === "organisation" ? "Your organisation allows" : "This session allows";
      return { code: -32006, message: "conflict", data: { reason: `${who} reasoning effort up to ${model.limit}.` } };
    }
    next.effort = effort;
  }
  if ("temperature" in params) {
    const temperature = params["temperature"] as number | null;
    if (temperature !== null && !model.takesTemperature) {
      return { code: -32006, message: "conflict", data: { reason: `${model.name} takes no temperature.` } };
    }
    next.temperature = temperature;
  }
  choices.set(session, next);
  session.log.append(
    "session_effort_changed",
    {
      ...(next.effort === null ? {} : { effort: next.effort }),
      ...(next.temperature === null ? {} : { temperature: next.temperature }),
      command_id: params["command_id"],
    },
    { kind: "user", subject },
  );
  return null;
}
