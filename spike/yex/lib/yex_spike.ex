defmodule YexSpike.Application do
  @moduledoc false
  use Application

  def start(_type, _args) do
    :ets.new(:yex_spike_stats, [:named_table, :public, :set])
    YexSpike.Store.ensure_database!()

    children = [
      {Postgrex, YexSpike.Store.opts() ++ [name: YexSpike.PG, pool_size: 5]},
      {Phoenix.PubSub, name: YexSpike.PubSub},
      {Registry, keys: :unique, name: YexSpike.Registry},
      {DynamicSupervisor, name: YexSpike.DocSup, strategy: :one_for_one},
      YexSpike.Endpoint
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: YexSpike.Sup)
  end
end

defmodule YexSpike.Stats do
  @moduledoc "A flat bag of measurements, read by GET /stats."
  def put(key, value), do: :ets.insert(:yex_spike_stats, {key, value})
  def all, do: :ets.tab2list(:yex_spike_stats) |> Map.new(fn {k, v} -> {inspect(k), v} end)

  def rss_kb do
    case File.read("/proc/self/status") do
      {:ok, s} ->
        [_, kb] = Regex.run(~r/VmRSS:\s+(\d+) kB/, s)
        String.to_integer(kb)

      _ ->
        nil
    end
  end
end

defmodule YexSpike.Docs do
  @moduledoc "One SharedDoc process per document name, started on first join."
  alias Yex.Sync.SharedDoc

  def via(name), do: {:via, Registry, {YexSpike.Registry, name}}

  def lookup(name) do
    case Registry.lookup(YexSpike.Registry, name) do
      [{pid, _}] -> if Process.alive?(pid), do: pid, else: nil
      [] -> nil
    end
  end

  def ensure(name, tries \\ 50)
  def ensure(_name, 0), do: {:error, :registry_never_cleared}

  def ensure(name, tries) do
    case Registry.lookup(YexSpike.Registry, name) do
      [{pid, _}] ->
        if Process.alive?(pid) do
          {:ok, pid}
        else
          # The registry has not yet seen the old process die.
          Process.sleep(2)
          ensure(name, tries - 1)
        end

      [] ->
        spec = %{
          id: name,
          start:
            {SharedDoc, :start_link,
             [
               [
                 doc_name: name,
                 persistence: YexSpike.Store,
                 auto_exit: true,
                 auto_exit_delay: 30_000,
                 trap_exit: true
               ],
               [name: via(name)]
             ]},
          restart: :temporary,
          shutdown: 10_000
        }

        case DynamicSupervisor.start_child(YexSpike.DocSup, spec) do
          {:ok, pid} -> {:ok, pid}
          {:error, {:already_started, pid}} -> {:ok, pid}
          other -> other
        end
    end
  end
end

defmodule YexSpike.Store do
  @moduledoc """
  Persistence for SharedDoc: every update appended to `yex_updates` before it is
  broadcast, a snapshot in `yex_snapshots` every #{500} updates and when the process
  stops, with the updates it covers deleted in the same transaction.
  """
  @behaviour Yex.Sync.SharedDoc.PersistenceBehaviour
  @compact_every 500
  @pg YexSpike.PG
  @db "yex_spike_1353"

  def opts,
    do: [
      hostname: "localhost",
      port: 25432,
      username: "troupe",
      password: "troupe",
      database: @db
    ]

  def ensure_database! do
    {:ok, pid} = Postgrex.start_link(Keyword.put(opts(), :database, "postgres"))

    case Postgrex.query(pid, "CREATE DATABASE #{@db}", []) do
      {:ok, _} -> :ok
      {:error, %Postgrex.Error{postgres: %{code: :duplicate_database}}} -> :ok
    end

    GenServer.stop(pid)
    {:ok, pid} = Postgrex.start_link(opts())

    for sql <- [
          "CREATE TABLE IF NOT EXISTS yex_updates (id bigserial PRIMARY KEY, doc text NOT NULL, data bytea NOT NULL, at timestamptz NOT NULL DEFAULT now())",
          "CREATE INDEX IF NOT EXISTS yex_updates_doc ON yex_updates (doc, id)",
          "CREATE TABLE IF NOT EXISTS yex_snapshots (doc text PRIMARY KEY, data bytea NOT NULL, upto bigint NOT NULL, at timestamptz NOT NULL DEFAULT now())"
        ] do
      Postgrex.query!(pid, sql, [])
    end

    GenServer.stop(pid)
  end

  @impl true
  def bind(_arg, name, doc) do
    t0 = System.monotonic_time(:microsecond)

    {snapshot, upto} =
      case Postgrex.query!(@pg, "SELECT data, upto FROM yex_snapshots WHERE doc = $1", [name]).rows do
        [[data, upto]] -> {data, upto}
        [] -> {nil, 0}
      end

    updates =
      Postgrex.query!(
        @pg,
        "SELECT data FROM yex_updates WHERE doc = $1 AND id > $2 ORDER BY id",
        [name, upto]
      ).rows
      |> Enum.map(fn [u] -> u end)

    t1 = System.monotonic_time(:microsecond)
    all = if snapshot, do: [snapshot | updates], else: updates

    if all != [] do
      {:ok, merged} = Yex.merge_updates(all)
      :ok = Yex.apply_update(doc, merged)
    end

    t2 = System.monotonic_time(:microsecond)

    YexSpike.Stats.put({:bind, name}, %{
      at: DateTime.utc_now(),
      snapshot_bytes: if(snapshot, do: byte_size(snapshot), else: 0),
      updates: length(updates),
      read_us: t1 - t0,
      apply_us: t2 - t1
    })

    %{since_compact: length(updates)}
  end

  @impl true
  def update_v1(state, update, name, doc) do
    t0 = System.monotonic_time(:microsecond)
    Postgrex.query!(@pg, "INSERT INTO yex_updates (doc, data) VALUES ($1, $2)", [name, update])
    us = System.monotonic_time(:microsecond) - t0
    :ets.update_counter(:yex_spike_stats, {:insert_us_sum, name}, us, {{:insert_us_sum, name}, 0})
    :ets.update_counter(:yex_spike_stats, {:inserts, name}, 1, {{:inserts, name}, 0})
    n = state.since_compact + 1

    if n >= @compact_every do
      compact(name, doc)
      %{since_compact: 0}
    else
      %{since_compact: n}
    end
  end

  @impl true
  def unbind(_state, name, doc) do
    compact(name, doc)
    :ok
  end

  def compact(name, doc) do
    t0 = System.monotonic_time(:microsecond)
    {:ok, data} = Yex.encode_state_as_update(doc)

    Postgrex.transaction(@pg, fn conn ->
      [[upto]] =
        Postgrex.query!(conn, "SELECT coalesce(max(id), 0) FROM yex_updates WHERE doc = $1", [
          name
        ]).rows

      Postgrex.query!(
        conn,
        "INSERT INTO yex_snapshots (doc, data, upto) VALUES ($1, $2, $3) ON CONFLICT (doc) DO UPDATE SET data = EXCLUDED.data, upto = greatest(yex_snapshots.upto, EXCLUDED.upto), at = now()",
        [name, data, upto]
      )

      Postgrex.query!(conn, "DELETE FROM yex_updates WHERE doc = $1 AND id <= $2", [name, upto])
    end)

    YexSpike.Stats.put({:compact, name}, %{
      bytes: byte_size(data),
      us: System.monotonic_time(:microsecond) - t0
    })
  end
end

defmodule YexSpike.Agent do
  @moduledoc """
  An agent's edit applied as a peer: a document with the agent's own client id is built
  from the shared state, edited inside a transaction whose origin names the agent, and
  its diff applied to the shared document. The client id is what travels; the origin
  does not leave this node. The `authors` map says whose client id is whose.
  """
  alias Yex.Sync.SharedDoc

  def client_id(agent), do: :erlang.phash2({:agent, agent}, 1_073_741_824) + 1_000_000_000

  def insert(name, agent, index, content) do
    edit(name, agent, fn text ->
      len = Yex.Text.length(text)
      Yex.Text.insert(text, min(index, len), content)
    end)
  end

  def replace(name, agent, from, len, content) do
    edit(name, agent, fn text ->
      Yex.Text.delete(text, from, len)
      Yex.Text.insert(text, from, content)
    end)
  end

  def edit(name, agent, fun) do
    {:ok, pid} = YexSpike.Docs.ensure(name)
    id = client_id(agent)
    origin = "agent:" <> agent
    parent = self()

    t0 = System.monotonic_time(:microsecond)

    reply =
      SharedDoc.update_doc(pid, fn doc ->
        {:ok, state} = Yex.encode_state_as_update(doc)
        peer = Yex.Doc.with_options(%Yex.Doc.Options{client_id: id})
        :ok = Yex.apply_update(peer, state)
        {:ok, sv} = Yex.encode_state_vector(peer)
        Yex.Doc.monitor_update(peer)

        Yex.Doc.transaction(peer, origin, fn ->
          Yex.Map.set(Yex.Doc.get_map(peer, "authors"), Integer.to_string(id), origin)
          fun.(Yex.Doc.get_text(peer, "codemirror"))
        end)

        seen_origin =
          receive do
            {:update_v1, _update, o, _} -> o
          after
            0 -> :none
          end

        send(parent, {:seen_origin, seen_origin})
        {:ok, diff} = Yex.encode_state_as_update(peer, sv)
        :ok = Yex.apply_update(doc, diff)
        Yex.Doc.destroy(peer)
      end)

    seen =
      receive do
        {:seen_origin, o} -> o
      after
        1000 -> :none
      end

    %{
      result: inspect(reply),
      client_id: id,
      origin_seen_by_peer_observer: inspect(seen),
      us: System.monotonic_time(:microsecond) - t0
    }
  end
end

defmodule YexSpike.UserSocket do
  use Phoenix.Socket
  channel("doc:*", YexSpike.DocChannel)

  @impl true
  def connect(_params, socket, _info), do: {:ok, socket}

  @impl true
  def id(_socket), do: nil
end

defmodule YexSpike.DocChannel do
  use Phoenix.Channel
  require Logger
  alias Yex.Sync.SharedDoc

  @impl true
  def join("doc:" <> name, _params, socket) do
    {:ok, pid} = YexSpike.Docs.ensure(name)
    SharedDoc.observe(pid)
    ref = Process.monitor(pid)
    {:ok, assign(socket, doc_name: name, doc_pid: pid, doc_ref: ref)}
  end

  @impl true
  def handle_in("yjs_sync", {:binary, chunk}, socket) do
    SharedDoc.start_sync(socket.assigns.doc_pid, chunk)
    {:noreply, socket}
  end

  def handle_in("yjs", {:binary, chunk}, socket) do
    SharedDoc.send_yjs_message(socket.assigns.doc_pid, chunk)
    {:noreply, socket}
  end

  @impl true
  def handle_info({:yjs, message, _proc}, socket) do
    push(socket, "yjs", {:binary, message})
    {:noreply, socket}
  end

  def handle_info({:DOWN, ref, :process, pid, reason}, %{assigns: %{doc_ref: ref}} = socket) do
    name = socket.assigns.doc_name
    t0 = System.monotonic_time(:microsecond)
    Logger.warning("doc #{name}: SharedDoc #{inspect(pid)} went down: #{inspect(reason)}")

    case YexSpike.Docs.ensure(name) do
      {:ok, new_pid} ->
        SharedDoc.observe(new_pid)
        new_ref = Process.monitor(new_pid)
        push(socket, "yjs_resync", %{})

        YexSpike.Stats.put({:restarted, name, self()}, %{
          reason: inspect(reason),
          us: System.monotonic_time(:microsecond) - t0
        })

        {:noreply, assign(socket, doc_pid: new_pid, doc_ref: new_ref)}

      error ->
        push(socket, "yjs_server_down", %{})
        {:stop, {:shared_doc_unavailable, error}, socket}
    end
  end
end

defmodule YexSpike.Router do
  use Plug.Router
  alias Yex.Sync.SharedDoc

  plug(:match)
  plug(Plug.Parsers, parsers: [:urlencoded])
  plug(:dispatch)

  get "/" do
    conn
    |> put_resp_content_type("text/html")
    |> send_file(200, Application.app_dir(:yex_spike, "priv/static/index.html"))
  end

  post "/agent/:doc" do
    p = conn.params

    reply =
      case p["op"] do
        "replace" ->
          YexSpike.Agent.replace(
            doc,
            p["agent"],
            String.to_integer(p["from"]),
            String.to_integer(p["len"]),
            p["text"]
          )

        _ ->
          YexSpike.Agent.insert(doc, p["agent"], String.to_integer(p["index"] || "0"), p["text"])
      end

    json(conn, reply)
  end

  post "/kill/:doc" do
    case YexSpike.Docs.lookup(doc) do
      nil ->
        json(conn, %{killed: false})

      pid ->
        Process.exit(pid, :kill)
        json(conn, %{killed: inspect(pid), rss_kb: YexSpike.Stats.rss_kb()})
    end
  end

  get "/text/:doc" do
    case YexSpike.Docs.lookup(doc) do
      nil ->
        json(conn, %{running: false})

      pid ->
        d = SharedDoc.get_doc(pid)
        text = Yex.Doc.get_text(d, "codemirror") |> Yex.Text.to_string()
        authors = Yex.Doc.get_map(d, "authors") |> Yex.Map.to_json()
        json(conn, %{running: true, length: String.length(text), text: text, authors: authors})
    end
  end

  get "/stats" do
    docs =
      for {name, pid} <-
            Registry.select(YexSpike.Registry, [{{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}]) do
        {name, %{pid: inspect(pid), process_memory: Process.info(pid, :memory) |> elem(1)}}
      end
      |> Map.new()

    json(conn, %{
      rss_kb: YexSpike.Stats.rss_kb(),
      erlang_total: :erlang.memory(:total),
      docs: docs,
      stats: YexSpike.Stats.all() |> Map.new(fn {k, v} -> {k, inspect(v)} end)
    })
  end

  match _ do
    send_resp(conn, 404, "not found")
  end

  defp json(conn, body) do
    conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(body))
  end
end

defmodule YexSpike.Endpoint do
  use Phoenix.Endpoint, otp_app: :yex_spike

  socket("/socket", YexSpike.UserSocket, websocket: true, longpoll: false)

  plug(Plug.Static, at: "/", from: :yex_spike, only: ~w(app.js app.js.map))
  plug(YexSpike.Router)
end
