// What a draft of several answers sends, and what is still missing.

import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { EMPTY_DRAFT, answersOf, missingOf, pickOption, questionTitle, toolTarget, typeWords, valueOf } from "../src/index.js";
import type { AskedQuestion } from "../src/index.js";

const q = (id: string, multiple: boolean, required = true): AskedQuestion => ({
  id,
  question: `${id}?`,
  options: [{ label: "x", description: null }, { label: "y", description: null }],
  multiple,
  required,
});

describe("several questions' drafts", () => {
  it("takes one option or the words in a single choice, and both in a multiple one", () => {
    const one = q("a", false);
    const picked = pickOption(one, typeWords(one, EMPTY_DRAFT, "green"), "x");
    assert.equal(valueOf(picked), "x");
    assert.equal(valueOf(typeWords(one, picked, "green")), "green");

    const many = q("b", true);
    let draft = pickOption(many, EMPTY_DRAFT, "x");
    draft = pickOption(many, draft, "y");
    draft = typeWords(many, draft, " and z ");
    assert.equal(valueOf(draft), "x, y, and z");
    assert.equal(valueOf(pickOption(many, draft, "x")), "y, and z");
  });

  it("sends the filled ones by id, and misses only the required ones", () => {
    const list = [q("a", false), q("b", true), q("c", false, false)];
    const answers = answersOf(list, { a: { picked: ["x"], words: "" }, b: { picked: [], words: "  " } });
    assert.deepEqual(answers, { a: "x" });
    assert.deepEqual(missingOf(list, answers), ["b"]);
    assert.deepEqual(missingOf(list, { a: "x", b: "y" }), []);
  });

  it("is said by its count and the first", () => {
    const questions = [{ question: "Which colour?" }, { question: "Which size?" }];
    assert.equal(questionTitle({ question: "2 questions:", questions }), "2 questions: Which colour?");
    assert.equal(questionTitle({ question: "Ship it?" }), "Ship it?");
    assert.equal(questionTitle({}), "a question");
    assert.equal(toolTarget("ask_user", { questions }), "2 questions: Which colour?");
  });
});
