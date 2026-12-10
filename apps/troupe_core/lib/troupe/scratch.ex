defmodule Troupe.Scratch do
  @moduledoc """
  A session's scratchpad: named documents an agent shows a person beside the chat
  (issue #472).

  A long answer - a plan, a report, a comparison, a diagram, a table - written as
  assistant text scrolls away and cannot be revised without printing it again. `show`
  writes it here instead, and each write is a durable `scratch_updated` event, so every
  client attached learns of it as it happens and one that attaches later, reconnects or
  replays learns of it from the log.

  **Where the documents are.** In the session's own directory, beside its log and blobs:
  `<state>/sessions/<workspace>/<id>/scratch/<name>`. Not under `session:/`, which is the
  checkout the agent works in: a document about the work is not the work, two sessions in
  one checkout would write over each other's `plan.md`, and an erasure, which deletes the
  session's directory, would leave it behind. They are addressed as `scratch:/<name>`, a
  mount of their own, resolved by `Troupe.Mounts.resolve/3` like any other path, and a
  client reads one with `fs.read`, the one read path the protocol has.

  **What the log says.** The listing is a fold over the log's `scratch_updated` events,
  the latest of each name, so it is the same for a running session and a dormant one and
  rebuilt by a replay. The documents themselves are files; their words are in the log
  already, as the `show` call's arguments, and a revision's as the `patch` call's
  (`patch/4`), which carries the change and not the document again. Between compactions
  nothing replaces those, so the prompt prefix stays the same; a compaction, where it
  changes anyway, leaves each out for a pointer, and the agent reads a document back with
  `read_file`, here and nowhere else (`readable/2`).

  **After a sleep.** The files do not outlive the directory beside the log: a pod's
  dormancy erases it with the log, and a wake or a read from storage brings back the log
  alone. So the log is where they come back from. Listing a session's documents
  (`list/1`), and so `patch`, `read_file` and a client's `fs.read` of one, writes each
  listed document whose file is not here as its last version left it, from the calls the
  log holds: a `show`'s content, then each `patch`'s change in order, every version held
  to the hash its `scratch_updated` carries. A compaction does not stand in the way: it
  changes the conversation, and the calls stay in the log as they were made. One whose
  words cannot be had again (a call the log does not hold as it was made, a version that
  does not hash as logged) is listed as `lost`, and `patch` and `read_file` refuse it
  saying so, rather than offering a document that does not open or words its log never
  had.
  """

  alias Troupe.{Config, Mounts}
  alias Troupe.Protocol.{Digest, Event}
  alias Troupe.Session.Log
  alias Troupe.Sessions.Index

  @kinds ~w(markdown mermaid json csv text)

  # A file name every file system Troupe runs on takes as it is, and the same under any
  # case: Windows and macOS fold case, so `Plan.md` and `plan.md` would be one file and
  # two documents. A name is lowered before it is checked.
  @name ~r/\A[a-z0-9][a-z0-9._-]{0,63}\z/
  # Names Windows keeps for devices, with or without an extension.
  @reserved ~w(con prn aux nul) ++
              Enum.map(1..9, &"com#{&1}") ++ Enum.map(1..9, &"lpt#{&1}")

  @type document :: %{
          optional(:lost) => true,
          name: String.t(),
          path: String.t(),
          kind: String.t(),
          title: String.t(),
          size: non_neg_integer(),
          hash: String.t(),
          version: pos_integer(),
          updated_at: String.t() | nil
        }

  @doc "The kinds a document may be, which is how a client shows it."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc """
  A document's name as it is stored, or the sentence a model reads when it is refused.

  A name is a file name: lowered, then letters, digits, `.`, `-` and `_`, starting with
  a letter or digit. A separator, `..` or a control character is refused by name, so the
  model is told what was wrong rather than what is allowed.
  """
  @spec name(term()) :: {:ok, String.t()} | {:error, String.t()}
  def name(name) when is_binary(name) do
    lowered = String.downcase(name)

    cond do
      String.contains?(name, ["/", "\\"]) ->
        {:error,
         "A document's name is a file name, not a path: #{inspect(name)} has a separator. " <>
           "Use a name such as plan.md."}

      String.contains?(name, "..") ->
        {:error, "A document's name may not contain \"..\". Use a name such as plan.md."}

      String.match?(name, ~r/[\x00-\x1F\x7F]/) ->
        {:error,
         "A document's name may not contain a control character. Use a name such as plan.md."}

      not Regex.match?(@name, lowered) ->
        {:error,
         "A document's name is at most 64 lowercase letters, digits, '.', '-' and '_', " <>
           "starting with a letter or digit: #{inspect(name)} is not. Use a name such as plan.md."}

      (lowered |> String.split(".") |> hd()) in @reserved ->
        {:error,
         "#{inspect(name)} is a name Windows keeps for a device. Use another, such as plan.md."}

      true ->
        {:ok, lowered}
    end
  end

  def name(_name), do: {:error, "A document's name must be a string, such as plan.md."}

  @doc "A document's kind, `markdown` when none is given, or the sentence it is refused with."
  @spec kind(term()) :: {:ok, String.t()} | {:error, String.t()}
  def kind(nil), do: {:ok, "markdown"}
  def kind(kind) when kind in @kinds, do: {:ok, kind}

  def kind(kind),
    do: {:error, "kind is one of markdown, mermaid, json, csv or text, not #{inspect(kind)}."}

  @doc """
  Write or replace a document and log it.

  Refused, with a sentence the model can act on, past `scratch_max_bytes` for the
  document or, for a name the session has not used, past `scratch_max_documents`. One
  write at a time per session, so two calls in one response count their versions in
  order.
  """
  @spec write(Troupe.Tool.Ctx.t(), map()) :: {:ok, document()} | {:error, String.t()}
  def write(ctx, %{name: name, kind: kind, title: title, content: content}) do
    config = ctx.config || %Config{}

    if byte_size(content) > config.scratch_max_bytes do
      {:error,
       "The document is #{byte_size(content)} bytes, and a scratchpad document is at most " <>
         "#{config.scratch_max_bytes} (scratch_max_bytes). Show a shorter one, or split it " <>
         "across names."}
    else
      :global.trans(
        {{__MODULE__, ctx.session_id}, self()},
        fn -> write_locked(ctx, config, name, kind, title, content) end,
        [node()]
      )
    end
  end

  defp write_locked(ctx, config, name, kind, title, content) do
    documents = listed(ctx.session_id)
    previous = Enum.find(documents, &(&1.name == name))

    if previous == nil and length(documents) >= config.scratch_max_documents do
      {:error,
       "This session's scratchpad holds #{length(documents)} documents, the most it takes " <>
         "(scratch_max_documents). Replace one by showing it again under its name, or " <>
         "answer in the chat."}
    else
      put(ctx, %{name: name, kind: kind, title: title}, content, previous)
    end
  end

  @doc """
  Revise a document in place and log the result as its next version: `old`, which must
  appear in it exactly once, replaced with `new`, or with no `old` (`nil` or `""`), `new`
  added to its end (`revise/3`). Its title and kind stay as they were.

  Refused, with a sentence the model can act on, for a name the session has not shown, a
  span that is not in the document or is in it more than once, and a result past
  `scratch_max_bytes`. Under the same lock as `write/2`, so two patches in one response
  each revise what the other left.
  """
  @spec patch(Troupe.Tool.Ctx.t(), String.t(), String.t() | nil, String.t()) ::
          {:ok, document()} | {:error, String.t()}
  def patch(ctx, name, old, new) do
    config = ctx.config || %Config{}

    :global.trans(
      {{__MODULE__, ctx.session_id}, self()},
      fn -> patch_locked(ctx, config, name, old, new) end,
      [node()]
    )
  end

  defp patch_locked(ctx, config, name, old, new) do
    case Enum.find(listed(ctx.session_id), &(&1.name == name)) do
      nil ->
        {:error,
         "#{name} is not a document on this session's scratchpad. Show it first with show; " <>
           "patch revises a document show put there."}

      %{lost: true} ->
        {:error, lost(name)}

      previous ->
        with {:ok, content} <- words(ctx.session_id, name),
             {:ok, revised} <- revised(content, old, new, name),
             :ok <- fits(revised, config) do
          put(ctx, previous, revised, previous)
        end
    end
  end

  defp words(session_id, name) do
    with {:ok, path} <- resolve(session_id, name),
         {:ok, content} <- File.read(path) do
      {:ok, content}
    else
      {:error, reason} ->
        {:error,
         "#{name} could not be read (#{:file.format_error(reason)}). Show it again under " <>
           "its name."}
    end
  end

  defp revised(content, old, new, name) do
    case revise(content, old, new) do
      {:ok, revised} ->
        {:ok, revised}

      {:error, :not_found} ->
        {:error,
         "old_string is not in #{name} as written. Read it with " <>
           "read_file(path: \"scratch:/#{name}\") and give a span of it exactly, or leave " <>
           "old_string out to add new_string to its end."}

      {:error, {:found, n}} ->
        {:error,
         "old_string appears #{n} times in #{name}. Give more of the text around it, so " <>
           "that it appears once."}
    end
  end

  defp fits(content, config) do
    if byte_size(content) > config.scratch_max_bytes do
      {:error,
       "The revised document would be #{byte_size(content)} bytes, and a scratchpad " <>
         "document is at most #{config.scratch_max_bytes} (scratch_max_bytes). Shorten it, " <>
         "or split it across names."}
    else
      :ok
    end
  end

  @doc """
  A document's words with one revision made, the rule `patch/4` writes by: `old`, which
  must appear in them exactly once, replaced with `new`; or with no `old`, `new` added to
  the end, on a line of its own, so a document written in parts reads as one.
  """
  @spec revise(String.t(), String.t() | nil, String.t()) ::
          {:ok, String.t()} | {:error, :not_found | {:found, pos_integer()}}
  def revise(content, old, new) when old in [nil, ""] do
    if content == "" or String.ends_with?(content, "\n") or String.starts_with?(new, "\n"),
      do: {:ok, content <> new},
      else: {:ok, content <> "\n" <> new}
  end

  def revise(content, old, new) do
    case length(:binary.matches(content, old)) do
      1 -> {:ok, String.replace(content, old, new, global: false)}
      0 -> {:error, :not_found}
      n -> {:error, {:found, n}}
    end
  end

  # A document's words written, and logged as the next version of its name: `show`'s whole
  # document and `patch`'s revision alike, each a `scratch_updated` under the call.
  defp put(ctx, %{name: name, kind: kind, title: title}, content, previous) do
    with {:ok, path} <- resolve(ctx.session_id, name),
         :ok <- File.write(path, content) do
      document = %{
        name: name,
        path: "scratch:/" <> name,
        kind: kind,
        title: title,
        size: byte_size(content),
        hash: hash(content),
        version: if(previous, do: previous.version + 1, else: 1),
        updated_at: nil
      }

      Log.append(
        ctx.session_id,
        ctx.agent_path,
        :scratch_updated,
        event_data(document, ctx.call_id)
      )

      {:ok, document}
    else
      {:error, reason} ->
        {:error, "The document could not be written: #{:file.format_error(reason)}."}
    end
  end

  # Through the mount table, as every other write is: the name was checked already, and
  # the table holds it to the scratchpad's directory however it is spelled.
  defp resolve(session_id, name) do
    case dir(session_id) do
      nil ->
        {:error, :enoent}

      dir ->
        File.mkdir_p!(dir)

        case Mounts.resolve(Mounts.new([entry(dir, :rw)]), "scratch:/" <> name, :write) do
          {:ok, path, _entry} -> {:ok, path}
          {:error, _reason} -> {:error, :eacces}
        end
    end
  end

  # Everything a client shows of a document but its words, and the call that wrote it, so
  # a transcript can put the card where the call was.
  defp event_data(document, call_id) do
    data = document |> to_json() |> Map.delete("updated_at")
    if is_binary(call_id), do: Map.put(data, "call_id", call_id), else: data
  end

  @doc """
  The session's documents, the latest of each name, in the order each was first shown:
  a fold over its log, running or dormant.

  Given the session, each document whose file is not here as its last version left it is
  written again from the log first, under the lock `write/2` takes, and one that cannot be
  is `lost: true`. Given events, the fold alone.
  """
  @spec list(String.t() | [Event.t()]) :: [document()]
  def list(session_id) when is_binary(session_id) do
    :global.trans({{__MODULE__, session_id}, self()}, fn -> listed(session_id) end, [node()])
  end

  def list(events) when is_list(events) do
    events
    |> Enum.filter(&(&1.type == "scratch_updated"))
    |> Enum.reduce({[], %{}}, fn %Event{data: data, ts: ts}, {order, latest} ->
      name = data["name"]
      order = if Map.has_key?(latest, name), do: order, else: [name | order]
      {order, Map.put(latest, name, document(data, ts))}
    end)
    |> then(fn {order, latest} ->
      order |> Enum.reverse() |> Enum.map(&Map.fetch!(latest, &1))
    end)
  end

  defp document(data, ts) do
    %{
      name: data["name"],
      path: data["path"] || "scratch:/" <> data["name"],
      kind: data["kind"],
      title: data["title"],
      size: data["size"],
      hash: data["hash"],
      version: data["version"],
      updated_at: ts
    }
  end

  # The listing, with every document brought back that can be: under the session's lock,
  # which `write/2` and `patch/4` hold already when they call it.
  defp listed(session_id) do
    events = Troupe.replay_from(session_id, 0)
    events |> list() |> brought_back(session_id, events)
  end

  defp brought_back([], _session_id, _events), do: []

  defp brought_back(documents, session_id, events) do
    case dir(session_id) && Enum.reject(documents, &here?(session_id, &1)) do
      empty when empty in [nil, []] ->
        documents

      missing ->
        words = rebuilt(events)

        lost =
          for document <- missing,
              not written_again?(session_id, document, words),
              into: MapSet.new(),
              do: document.name

        Enum.map(documents, &marked(&1, lost))
    end
  end

  defp marked(document, lost) do
    if MapSet.member?(lost, document.name), do: Map.put(document, :lost, true), else: document
  end

  # The file is there at the last version's size. Every write logs the size it wrote, so a
  # file of another size is not the last version.
  defp here?(session_id, %{name: name, size: size}) do
    with {:ok, path} <- resolve(session_id, name),
         {:ok, %File.Stat{type: :regular, size: ^size}} <- File.stat(path) do
      true
    else
      _not_here -> false
    end
  end

  defp written_again?(session_id, document, words) do
    with {:ok, content} <- Map.fetch(words, document.name),
         {:ok, path} <- resolve(session_id, document.name),
         :ok <- File.write(path, content) do
      true
    else
      _lost -> false
    end
  end

  # Each document's latest words as the log's calls wrote them: a `show` call's content,
  # and each `patch` call's change made to the version before, by the rule `patch/4`
  # writes by. A version is kept only where its words hash as its `scratch_updated` says,
  # so a call the log does not hold as it was made leaves the document out, and every
  # patch after it, until a `show` writes it whole again. A call is the latest of its id
  # the agent made before the event, since a gateway may repeat ids across responses.
  defp rebuilt(events) do
    {_calls, words} = Enum.reduce(events, {%{}, %{}}, &rebuild/2)
    for {name, content} when is_binary(content) <- words, into: %{}, do: {name, content}
  end

  # The two tools that write the scratchpad, by the names they are called with.
  defp rebuild(
         %Event{type: "tool_call_started", agent: agent, data: %{"call_id" => id, "name" => tool} = data},
         {calls, words}
       )
       when tool in ["show", "patch"] do
    {Map.put(calls, {agent, id}, {tool, data["args"]}), words}
  end

  defp rebuild(%Event{type: "scratch_updated", agent: agent, data: data}, {calls, words}) do
    name = data["name"]
    call = Map.get(calls, {agent, data["call_id"]})
    {calls, Map.put(words, name, version(call, Map.get(words, name), data["hash"]))}
  end

  defp rebuild(_event, acc), do: acc

  defp version({"show", %{"content" => content}}, _before, hash) when is_binary(content),
    do: as_logged(content, hash)

  defp version({"patch", %{"new_string" => new} = args}, before, hash)
       when is_binary(before) and is_binary(new) do
    case revise(before, args["old_string"], new) do
      {:ok, content} -> as_logged(content, hash)
      {:error, _not_once} -> nil
    end
  end

  defp version(_call, _before, _hash), do: nil

  defp as_logged(content, hash), do: if(hash(content) == hash, do: content)

  defp lost(name) do
    "#{name} was lost while the session slept: its words could not be brought back from " <>
      "the session's history. Show it again under its name with show, from what you know " <>
      "of it."
  end

  @doc """
  A document as `scratch.list` answers it, with `"lost" => true` for one whose words could
  not be brought back (`list/1`), and no `lost` otherwise.
  """
  @spec to_json(document()) :: map()
  def to_json(document) do
    json = %{
      "name" => document.name,
      "path" => document.path,
      "kind" => document.kind,
      "title" => document.title,
      "size" => document.size,
      "hash" => document.hash,
      "version" => document.version,
      "updated_at" => document.updated_at
    }

    if document[:lost], do: Map.put(json, "lost", true), else: json
  end

  @doc """
  Give a fork the documents its history shows (`Troupe.fork_session/2`): each its events
  list, copied from the parent's scratchpad while the parent's copy is still the version
  the fork's log names. One the parent has since replaced is not copied, so the fork is
  never handed words its log never saw: listing the fork's documents writes it again from
  that log (`list/1`).
  """
  @spec carry(String.t(), [Event.t()], Path.t()) :: :ok
  def carry(parent_id, events, session_dir) do
    with from when is_binary(from) <- dir(parent_id),
         [_ | _] = documents <- list(events) do
      to = Path.join(session_dir, "scratch")
      File.mkdir_p!(to)
      Enum.each(documents, &carry_one(&1, from, to))
    end

    :ok
  end

  defp carry_one(document, from, to) do
    with {:ok, content} <- File.read(Path.join(from, document.name)),
         true <- hash(content) == document.hash do
      File.write!(Path.join(to, document.name), content)
    end
  end

  @doc """
  The directory a session's documents are in, beside its log wherever its config put it,
  or `nil` for a session with no log here.
  """
  @spec dir(String.t()) :: Path.t() | nil
  def dir(session_id) do
    log =
      try do
        Log.path(session_id)
      catch
        :exit, _ -> Log.locate(session_id, roots())
      end

    log && Path.join(Path.dirname(log), "scratch")
  end

  defp roots do
    Index.roots()
  catch
    :exit, _ -> [nil]
  end

  @doc """
  The table a session's mounts have, with its scratchpad first: what a client's `fs.read`
  of `scratch:/<name>` resolves against. Read-only there, so `fs.upload` cannot put a
  document on the pad that no event announced.
  """
  @spec with_mount(Mounts.t(), String.t()) :: Mounts.t()
  def with_mount(%Mounts{} = mounts, session_id) do
    case dir(session_id) do
      nil -> mounts
      dir -> Mounts.new([entry(dir, :ro) | mounts.entries])
    end
  end

  @doc """
  Where `read_file` reads `scratch:/<name>`, the path a compaction's pointer names, or the
  sentence it is refused with.

  Against a table of the scratchpad alone, read-only: the agent reads its session's
  documents back, and writes them only with `show` and `patch`, which log each write. No
  other file tool and no command reaches the scratchpad.

  Listed first (`list/1`), so a document a sleep took is written again before it is read,
  and one that cannot be is refused as lost rather than as a name the pad does not have.
  """
  @spec readable(String.t() | nil, String.t()) :: {:ok, Path.t()} | {:error, String.t()}
  def readable(session_id, path) when is_binary(session_id) do
    documents = list(session_id)

    with {:ok, real, _entry} <-
           Mounts.resolve(with_mount(Mounts.new([]), session_id), path, :read),
         name = Path.basename(real),
         false <- Enum.any?(documents, &(&1.name == name and &1[:lost])),
         true <- File.regular?(real) do
      {:ok, real}
    else
      true -> {:error, lost(Path.basename(path))}
      _none -> not_on_pad(path)
    end
  end

  def readable(_session_id, path), do: not_on_pad(path)

  defp not_on_pad(path) do
    {:error,
     "#{path} is not a document on this session's scratchpad. A document is read as " <>
       "scratch:/<name>, the name it was shown under."}
  end

  defp entry(dir, mode), do: %{name: "scratch", kind: :scratch, root: dir, mode: mode}

  @doc "What `fs.read` answers as a document's `hash`, and `scratch_updated` carries."
  @spec hash(binary()) :: String.t()
  def hash(content),
    do: Digest.tagged(content)
end
