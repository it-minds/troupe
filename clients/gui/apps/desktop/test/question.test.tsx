// The budget question's panel (troupe-remote Decision 699): the harness's own options,
// each answered with its label, and a line for an amount typed in — which is the answer
// the question is for, and what a person could not give before.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { WebSocket as NodeWebSocket } from "ws";
import type { Entry } from "@troupe/client";
import { webTokenStore } from "@troupe/client";
import { QuestionPanel } from "../src/views/Question";
import { FakeDaemon } from "../../../packages/client/test/support/daemon.js";
import { startHarness } from "../../../packages/client/test/support/harness.js";
import type { Harness } from "../../../packages/client/test/support/harness.js";
import { button, render, says, sees, seesButton, sessionOpener, startOnTheList, type, waitFor } from "./support";

Element.prototype.scrollIntoView = function scrollIntoView() {};
globalThis.WebSocket = NodeWebSocket as unknown as typeof WebSocket;

type Question = Extract<Entry, { kind: "question" }>;

function budget(options: Question["options"]): Question {
  return {
    kind: "question",
    seq: 1,
    agent: ["root"],
    callId: "budget-1",
    question: "turns 40/40 (100%): the turn limit is a safety net against runaway loops and runaway spend.",
    options,
    multiple: false,
    asked: "budget",
    answer: undefined,
    closed: false,
  };
}

let unmount: (() => void) | null = null;

afterEach(() => {
  unmount?.();
  unmount = null;
});

describe("the budget question", () => {
  it("offers the harness's options and takes an amount typed in", async () => {
    const answers: string[] = [];
    const onAnswer = async (text: string | Record<string, string>): Promise<void> => {
      answers.push(String(text));
    };
    const entry = budget([
      { label: "+10 turns this run", description: "for the run in flight (about $0.30)" },
      { label: "no limit this session", description: "lift the turn limit" },
      { label: "stop", description: "stop here" },
    ]);

    ({ unmount } = render(<QuestionPanel entry={entry} canAnswer onAnswer={onAnswer} />));

    await waitFor(() => says("the turn limit is a safety net"), "the harness's words");
    const ten = await waitFor(() => button("+10 turns this run"), "the first option");
    expect(ten.title).toBe("for the run in flight (about $0.30)");
    await seesButton("stop");

    ten.click();
    await waitFor(() => answers.length === 1, "the option answered");
    expect(answers).toEqual(["+10 turns this run"]);

    const field = await waitFor(() => document.querySelector<HTMLInputElement>("input[aria-label='How much more, and for how long']"), "the amount field");
    type(field, "+50 session");
    const answer = await waitFor(() => button("Answer"), "the answer button");
    await waitFor(() => !answer.disabled, "the answer button enabled");
    answer.click();
    await waitFor(() => answers.length === 2, "the typed amount answered");
    expect(answers[1]).toBe("+50 session");
  });

  it("falls back to the three old answers when the daemon offered none", async () => {
    ({ unmount } = render(<QuestionPanel entry={budget([])} canAnswer onAnswer={async () => undefined} />));

    await waitFor(() => button("Spend one more slice"), "the old first answer");
    await seesButton("Stop here");
    await seesButton("Lift this limit for the session");
  });
});

describe("several questions asked at once", () => {
  const WORKSPACE = "/home/ada/batch";
  let daemon: FakeDaemon;
  let harness: Harness | null = null;
  const page = sessionOpener(() => daemon);

  beforeEach(async () => {
    localStorage.clear();
    startOnTheList();
    window.troupe = { name: "Test shell", version: "0", signInFlow: "device" };
    daemon = new FakeDaemon({ osUser: "ada" });
    await daemon.start();
    location.hash = `#daemon=${daemon.port}:${daemon.token}`;
  });

  afterEach(async () => {
    page.close();
    location.hash = "";
    delete (window as { troupe?: unknown }).troupe;
    await harness?.stop();
    harness = null;
    await daemon.stop();
  });

  const questions = [
    { id: "colour", question: "Which colour?", options: [{ label: "red" }, { label: "blue" }], multiple: false, required: true },
    { id: "extras", question: "Which extras?", options: [{ label: "tests" }, { label: "docs" }], multiple: true, required: true },
    { id: "why", question: "Anything else?", options: [], multiple: false, required: false },
  ];

  async function asked(): Promise<void> {
    const session = daemon.seed(WORKSPACE);
    harness = await startHarness();
    await harness.signIn({ store: webTokenStore() });
    localStorage.setItem("troupe.pref.planeUrl", harness.plane.baseUrl);
    localStorage.setItem("troupe.pref.appearance.chosen.alice@example.com", "yes");
    await page.open(WORKSPACE);
    daemon.ask(session.id, { call_id: "q-1", question: "3 questions:", questions });
  }

  const card = (): HTMLElement | null => document.querySelector<HTMLElement>(".approval.question");
  const words = (at: number): Promise<HTMLInputElement> =>
    waitFor(() => document.querySelector<HTMLInputElement>(`input[aria-label="Your answer to question ${at}"]`), `the words of question ${at}`);
  const pressed = (label: string): string | null | undefined => button(label, card()!)?.getAttribute("aria-pressed");

  it("are answered in one card", async () => {
    await asked();
    await sees("The session has 3 questions");
    for (const q of questions) await sees(q.question);
    await sees("optional");
    const send = await waitFor(() => button("Send answers"), "the send button");
    expect(send.disabled).toBe(true);
    await sees("0 of 3 answered");

    // A single choice takes one: typing clears the pick, and picking clears the words.
    (await waitFor(() => button("red"), "red")).click();
    type(await words(1), "green");
    await waitFor(() => pressed("red") === "false", "the pick cleared");
    (await waitFor(() => button("blue"), "blue")).click();
    await waitFor(() => (document.querySelector<HTMLInputElement>('input[aria-label="Your answer to question 1"]')!.value === ""), "the words cleared");

    // A multiple choice keeps its ticks beside the words.
    (await waitFor(() => button("tests"), "tests")).click();
    (await waitFor(() => button("docs"), "docs")).click();
    type(await words(2), "a changelog");
    await waitFor(() => !send.disabled, "every required question answered");
    await sees("2 of 3 answered");
    expect(daemon.calls.some((c) => c.method === "question.answer")).toBe(false);

    send.click();
    const sent = await waitFor(() => daemon.calls.find((c) => c.method === "question.answer"), "the one answer");
    expect(sent.params["answers"]).toEqual({ colour: "blue", extras: "tests, docs, a changelog" });
    expect(sent.params["text"]).toBe("");
    await sees("Asked 3 questions");
    await sees("Anything else? — left blank");
    await sees("Which colour? — blue");
  });

  it("keep what was filled in when the answer is refused", async () => {
    daemon.answersRefusal = "these still need an answer: extras";
    await asked();
    (await waitFor(() => button("blue"), "blue")).click();
    (await waitFor(() => button("tests"), "tests")).click();
    const send = await waitFor(() => button("Send answers"), "the send button");
    await waitFor(() => !send.disabled, "ready");
    send.click();

    await sees("these still need an answer: extras");
    await waitFor(() => pressed("blue") === "true" && pressed("tests") === "true", "the picks still pressed");
    await waitFor(() => !send.disabled, "the button back");
  });
});
