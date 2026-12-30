# Saving an MCP tool's answer to a file

A call to any server's tool can name a workspace file in the argument `save_answer_to`.
Troupe writes the answer there, and the agent is given the path, the size and the first 20
lines (at most 2 KiB) instead of the answer. It is for data the agent would only copy into a
file, a table for a report: nothing is typed out again, so no value changes and the output
limit does not apply.

The call must pass the rules of the MCP tool and the rules of `write_file` for that path, the
stricter holding, and you are asked at most once, shown where the answer goes. "Allow for the
session" then covers that tool's saves and no other write, and there is no "Always allow"
where the write is one of what asks. An agent without `write_file` is not offered the
argument. A server that has an argument of that name keeps it.

The file holds what the server sent: its one file (an image, an embedded resource), or its
text blocks joined, or its structured content as JSON. Nothing is written, and the call says
why, when the answer is over 16 MiB, holds several files, holds nothing to save, or cannot be
decoded; when the server reports an error; or when the file changed since the agent read it.
A file a marked server's answer was saved to is read by `read_file` behind a line saying it
is outside text, under any name; an edited copy, `grep`, a command and the files a rerun
starts on carry no line, and the agent's prompt is what says how to read them.

Back to [MCP servers and skills](mcp.md).
