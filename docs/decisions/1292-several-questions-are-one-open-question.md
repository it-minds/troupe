---
number: 1292
title: Several questions in one ask are one open question under one call id, each part with its own id, and the answer is a map the server checks before it closes the question
date: 2026-12-30
status: accepted
issue: 1653
paths:
  - apps/troupe_core/lib/troupe/tools/ask_user.ex
  - apps/troupe_core/lib/troupe/session/questions.ex
  - apps/troupe_protocol/lib/troupe/protocol/schema.ex
  - apps/troupe_gateway/lib/troupe/gateway/dispatch.ex
  - clients/gui/packages/client/src/questions.ts
  - clients/gui/apps/desktop/src/views/Question.tsx
  - clients/gui/apps/console/src/views/Remote.tsx
  - clients/tui/lib/troupe/ui/tui/question_draft.ex
symbols:
  - Troupe.Session.Questions.answer/4
  - Troupe.Tools.AskUser.normalize_batch/1
gist: "ask_user questions[2..6] = one question_asked, one call_id; question.answer takes answers {id: text}; required blanks refused; old clients send text"
---

An agent with three related questions had to ask them one after another, a turn for each. It may
now put two to six in one `ask_user`, single choice, multiple choice and free text together.

- **One open question.** The batch is one `question_asked` under the call's id, with its parts in
  `questions`. What counts, sleeps, wakes, notifies or closes on an open question reads the call
  id and needed no change. An event for each part would have made every one of those readers learn
  which parts belong together, and let half a batch be answered.
- **Each part has an id, and the answer is a map.** The agent names the ids or gets `q1`, `q2`.
  Order and prompt text identify nothing: two prompts may be alike.
- **The server checks the answer.** A required part left blank is refused with a sentence and the
  question stays open, so no client can hand the agent a gap it was not meant to have. A part the
  agent marked `required: false` may be blank, and the agent reads that it was left blank.
- **The first complete answer wins**, as for a single question, and a refused one takes nothing.
- **An older client still answers.** The fields it reads hold the whole batch as one free-text
  prompt, and its text is taken as the answer to all of it. The agent is told so. Refusing the
  text would have left a person on that client with a question they could not close.
- **Six parts and nine options.** Nine is what a digit reaches in the terminal. Six is what a
  card and a terminal window show without becoming a form.
- **The other questions keep one part.** A budget's, the failure guard's, an MCP server's and a
  workspace command's question each decide one thing, and an answer map to one is refused.

Not taken: questions that appear depending on an earlier answer. The agent asks again.

Extends Decision 651, whose question carried one text. That a question's wait is no working time
(Decision 1011) holds for the batch as a whole.
