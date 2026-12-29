---
number: 1284
title: An MCP tool's answer is saved to a workspace file by an argument of the call, judged by the tool's rules and by write_file's, and the model is given the path, the size and the first lines
date: 2026-12-29
status: accepted
issue: 1626
paths:
  - apps/troupe_core/lib/troupe/tools/save_answer.ex
  - apps/troupe_core/lib/troupe/tools.ex
  - apps/troupe_core/lib/troupe/mcp/tool.ex
  - apps/troupe_core/lib/troupe/mcp/stdio.ex
  - apps/troupe_core/lib/troupe/session/approvals.ex
  - apps/troupe_core/lib/troupe/session/writers.ex
  - apps/troupe_core/lib/troupe/tools/read_file.ex
  - apps/troupe_core/lib/troupe/session/proposals/trigger_rule.ex
gist: "save_answer_to on every mcp.* tool (specs/2 only, not where write_file is denied or the server has one): strictest of mcp and write_file(path), one question; <=16 MiB, one file, else nothing written; event saved {path, bytes, lines, hash, outside}; read_file marks by hash; session allow = this tool's saves, never write_file"
---

Issue #1626. Data a tool returned reached a file only by the model copying it out, which costs
its tokens twice, changes what it copies and stops at the output limit.

**An argument of the call.** Each `mcp.<server>.<tool>` is offered `save_answer_to`, added as
the request is built and taken out before the server is called. A server with an argument of
that name keeps it, and an agent that may not write files is not offered ours.

**Two judgements, one question.** The call passes the tool's own rules and those of
`write_file` for the path, the stricter holding, before the server is asked anything. A person
is asked once, with the path. Their yes for the session covers this tool's later saves and no
other write, and there is no "always": one rule could not say both.

**What is written** is the answer's one file, or its text as sent, or its structured value as
JSON. Several files, none, or more than 16 MiB, what an artifact's file may hold, writes nothing
and says so. A failure writes nothing.

**The model is given** the path, the lines, the size and the first 20 lines, at most 2 KiB. The
log keeps that text and `saved`, never the answer.

**Outside text stays marked.** The file holds the server's bytes alone. The event keeps their
hash and that the tool is marked, and `read_file` puts the fixed line before those bytes under
any name, for any agent of the session. An edited copy, `grep` and a command are covered by the
prompt's sentence only. This extends Decision 1146.

**A rerun repeats it.** The step names the file and its terms allow the tool and that path,
which extends Decision 1271. A finish counts the file as written whole, as Decision 847 counts a
`write_file`.

## Not chosen

- A wrapper tool taking a tool's name and arguments: rules, entitlements, the sensitive mark and
  the audit go by the tool's name, and each would have to look inside it.
- The marking written into the file: it would break the data.
- Saving a client's own tools' answers: the client hands over rendered text, its refusals
  included, so a refusal would be saved as data.
- A setting for the limit.

## If undone

A report's data goes back through the model, and a rerun cannot make it without one. Checking
one of the two rules alone makes a tool a way to write where `write_file` is refused.
