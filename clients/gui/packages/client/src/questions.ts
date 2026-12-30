// Several questions asked in one go (`ask_user` with `questions`): what a person has filled
// in, what is sent, and what is still missing. The desktop app and the console draw their
// own cards over these.

import type { QuestionOption } from "./transcript.js";

/** One of several questions asked at once. */
export interface AskedQuestion {
  id: string;
  question: string;
  options: QuestionOption[];
  multiple: boolean;
  required: boolean;
}

/** What a person has filled in for one question: ticked or picked labels, and own words. */
export interface Draft {
  picked: string[];
  words: string;
}

export const EMPTY_DRAFT: Draft = { picked: [], words: "" };

/**
 * A click on an option. A single choice takes it, and typed words go; a multiple choice
 * ticks or unticks it, and the words stay.
 */
export function pickOption(question: AskedQuestion, draft: Draft, label: string): Draft {
  if (!question.multiple) return { picked: [label], words: "" };
  const picked = draft.picked.includes(label) ? draft.picked.filter((l) => l !== label) : [...draft.picked, label];
  return { ...draft, picked };
}

/** Typing. In a single choice it takes the place of the pick. */
export function typeWords(question: AskedQuestion, draft: Draft, words: string): Draft {
  return { picked: !question.multiple && words !== "" ? [] : draft.picked, words };
}

/**
 * What the draft answers, as one text: the picked labels and then the words, joined with a
 * comma, as a single multiple-choice question is answered. Empty while nothing is filled in.
 */
export function valueOf(draft: Draft): string {
  const words = draft.words.trim();
  return [...draft.picked, ...(words ? [words] : [])].join(", ");
}

/** The `answers` a batch sends: the questions with an answer, by id. */
export function answersOf(questions: AskedQuestion[], drafts: Record<string, Draft>): Record<string, string> {
  return Object.fromEntries(
    questions.flatMap((q) => {
      const value = valueOf(drafts[q.id] ?? EMPTY_DRAFT);
      return value ? [[q.id, value]] : [];
    }),
  );
}

/** The ids of the required questions that `answers` leaves blank. */
export function missingOf(questions: AskedQuestion[], answers: Record<string, string>): string[] {
  return questions.filter((q) => q.required && !answers[q.id]?.trim()).map((q) => q.id);
}

/**
 * A question in a few words, from a `question_asked`'s data, a `question` entry or an
 * `ask_user`'s arguments: several are said by their count and the first.
 */
export function questionTitle(asked: { question?: unknown; questions?: unknown }): string {
  const list = Array.isArray(asked.questions) ? asked.questions : [];
  const first: unknown = list[0];
  const prompt = typeof first === "object" && first !== null ? (first as { question?: unknown }).question : undefined;
  if (typeof prompt === "string" && prompt !== "") return list.length > 1 ? `${list.length} questions: ${prompt}` : prompt;
  return typeof asked.question === "string" && asked.question !== "" ? asked.question : "a question";
}
