# Item 6, option (b)'s hazard: the server rebuilds its document from the file (new
# items), and a client that still holds the old document reconnects with an unsynced edit.
#
#     mix run --no-start scripts/rebuild.exs

Application.ensure_all_started(:y_ex)
text = fn doc -> Yex.Doc.get_text(doc, "codemirror") end
file = "line one\nline two\n"

server = Yex.Doc.with_options(%Yex.Doc.Options{client_id: 1})
Yex.Text.insert(text.(server), 0, file)

client = Yex.Doc.with_options(%Yex.Doc.Options{client_id: 2})
{:ok, s} = Yex.encode_state_as_update(server)
Yex.apply_update(client, s)

# The person types while offline.
Yex.Text.insert(text.(client), 8, " (edited)")

# Meanwhile `sed -i` rewrote the file, and the server rebuilds its document from it.
rebuilt = Yex.Doc.with_options(%Yex.Doc.Options{client_id: 3})
Yex.Text.insert(text.(rebuilt), 0, String.replace(file, "two", "2"))

# The client reconnects: sync step 1 and 2 in both directions.
{:ok, sv_rebuilt} = Yex.encode_state_vector(rebuilt)
{:ok, sv_client} = Yex.encode_state_vector(client)
{:ok, to_rebuilt} = Yex.encode_state_as_update(client, sv_rebuilt)
{:ok, to_client} = Yex.encode_state_as_update(rebuilt, sv_client)
Yex.apply_update(rebuilt, to_rebuilt)
Yex.apply_update(client, to_client)

IO.inspect(Yex.Text.to_string(text.(rebuilt)), label: "server after the client reconnects")
IO.inspect(Yex.Text.to_string(text.(client)), label: "client after it reconnects")

# Option (a)'s answer instead: keep the document, apply the file's change to it as a diff
# from a peer named for the shell, and let the client's edit merge.
kept = Yex.Doc.with_options(%Yex.Doc.Options{client_id: 1})
Yex.apply_update(kept, s)
shell = Yex.Doc.with_options(%Yex.Doc.Options{client_id: 4})
Yex.apply_update(shell, s)
{:ok, sv_shell} = Yex.encode_state_vector(shell)
# The diff of "line two" -> "line 2" at offset 14: delete 3, insert 1.
Yex.Text.delete(text.(shell), 14, 3)
Yex.Text.insert(text.(shell), 14, "2")
{:ok, shell_update} = Yex.encode_state_as_update(shell, sv_shell)
Yex.apply_update(kept, shell_update)

client2 = Yex.Doc.with_options(%Yex.Doc.Options{client_id: 2})
Yex.apply_update(client2, s)
Yex.Text.insert(text.(client2), 8, " (edited)")
{:ok, sv_kept} = Yex.encode_state_vector(kept)
{:ok, sv_client2} = Yex.encode_state_vector(client2)
{:ok, a} = Yex.encode_state_as_update(client2, sv_kept)
{:ok, b} = Yex.encode_state_as_update(kept, sv_client2)
Yex.apply_update(kept, a)
Yex.apply_update(client2, b)
IO.inspect(Yex.Text.to_string(text.(kept)), label: "diff-in: server")
IO.inspect(Yex.Text.to_string(text.(client2)), label: "diff-in: client")
