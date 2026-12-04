defmodule Troupe.Gateway.HeldFromReadTest do
  @moduledoc """
  Reading a log held from a later seq, as a pod's reader holds one restored from its latest
  checkpoint's segment on (#1194), over a real socket. The source here stands in for the
  reader: it holds the recorded log `manual` in segments of ten, from the one holding the
  latest checkpoint, and puts the segments before in front when asked, recording each ask.

  What is served from what is held, what is fetched back as far as the read needs, what is
  fetched whole first, and that none of it answers as if the log began at seq 1.
  """

  use ExUnit.Case, async: false

  alias Troupe.Gateway.Daemon
  alias Troupe.Paths
  alias Troupe.Protocol.{Client, Endpoint, Error, Event}

  @recorded Path.expand(Path.join([File.cwd!(), "..", "..", "test", "fixtures", "checkpoints"]))
  @segment 10

  defmodule Source do
    @moduledoc false
    @behaviour Troupe.Session.Log.Source

    def start(lines),
      do:
        Agent.start_link(fn -> %{lines: lines, logs: %{}, asked: [], fail: false} end,
          name: __MODULE__
        )

    def hold(session_id, path, first),
      do: Agent.update(__MODULE__, &put_in(&1, [:logs, session_id], {path, first}))

    def fail, do: Agent.update(__MODULE__, &%{&1 | fail: true})
    def asked, do: Agent.get(__MODULE__, &Enum.reverse(&1.asked))
    def first(session_id), do: Agent.get(__MODULE__, &elem(&1.logs[session_id], 1))

    @impl true
    def held_from(session_id) do
      case Agent.get(__MODULE__, & &1.logs[session_id]) do
        {_path, first} -> first
        nil -> 1
      end
    end

    @impl true
    def extend(session_id, seq) do
      Agent.get_and_update(__MODULE__, fn state ->
        state = %{state | asked: [seq | state.asked]}

        case state.logs[session_id] do
          _held when state.fail ->
            {{:error, :store_gone}, state}

          {path, _first} ->
            first = div(seq - 1, 10) * 10 + 1
            File.write!(path, Enum.drop(state.lines, first - 1))
            {:ok, put_in(state, [:logs, session_id], {path, first})}

          nil ->
            {:ok, state}
        end
      end)
    end
  end

  setup do
    base = Path.join(System.tmp_dir!(), "troupe-held-#{System.unique_integer([:positive])}")
    workspace = Path.join(base, "workspace")
    state_dir = Path.join(base, "state")
    File.mkdir_p!(workspace)
    File.mkdir_p!(state_dir)

    previous = System.get_env("TROUPE_STATE_HOME")
    System.put_env("TROUPE_STATE_HOME", state_dir)

    lines =
      @recorded
      |> Path.join("manual.jsonl")
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&(&1 <> "\n"))

    start_supervised!(%{id: Source, start: {Source, :start, [lines]}})
    Application.put_env(:troupe_core, :history_source, Source)

    endpoint = %Endpoint{kind: :unix, path: Path.join(base, "daemon.sock")}
    start_supervised!({Daemon, endpoint: endpoint, idle_shutdown_ms: :timer.hours(1)})

    on_exit(fn ->
      Application.delete_env(:troupe_core, :history_source)

      if previous,
        do: System.put_env("TROUPE_STATE_HOME", previous),
        else: System.delete_env("TROUPE_STATE_HOME")

      File.rm_rf!(base)
    end)

    log = Enum.map(lines, &Jason.decode!/1)
    %{workspace: workspace, state_dir: state_dir, endpoint: endpoint, lines: lines, log: log}
  end

  test "subscribe from the checkpoint is served from what is held and fetches nothing", context do
    id = held(context)
    latest = context.log |> Enum.filter(&(&1["type"] == "checkpoint")) |> List.last()
    through = latest["data"]["through"]
    head = List.last(context.log)["seq"]

    assert {:ok, answer} = Client.subscribe(connect(context), "session:" <> id, from: :checkpoint)
    assert answer["checkpoint"] == latest
    assert answer["from_seq"] == through
    refute Map.has_key?(answer, "first_seq")
    assert Enum.map(collect(head - through), & &1.seq) == Enum.to_list((through + 1)..head)

    assert Source.asked() == []
  end

  test "from_seq 0 is served from the first seq held, and the answer says which", context do
    id = held(context)
    first = Source.first(id)
    head = List.last(context.log)["seq"]

    assert {:ok, answer} = Client.subscribe(connect(context), "session:" <> id, from_seq: 0)
    assert answer["first_seq"] == first
    assert Enum.map(collect(head - first + 1), & &1.seq) == Enum.to_list(first..head)
    assert Source.asked() == []
  end

  test "a cursor below the first seq held is fetched back to and replayed from", context do
    id = held(context)
    head = List.last(context.log)["seq"]

    assert {:ok, answer} = Client.subscribe(connect(context), "session:" <> id, from_seq: 20)
    refute Map.has_key?(answer, "first_seq")
    assert Enum.map(collect(head - 20), & &1.seq) == Enum.to_list(21..head)
    assert Source.asked() == [21]
  end

  test "a page before the first seq held fetches back as far as it needs, once", context do
    id = held(context)
    whole = whole(context)
    first = Source.first(id)
    client = connect(context)

    assert {:ok, expected} = Client.session_events(client, whole, first, limit: 5)
    assert {:ok, ^expected} = Client.session_events(client, id, first, limit: 5)

    # The page and the event before it, which says whether the page begins a turn, and no
    # further: one segment back.
    [asked] = Source.asked()
    assert asked < first and asked > first - @segment
    assert Source.first(id) == first - @segment

    assert {:ok, ^expected} = Client.session_events(client, id, first, limit: 5)
    assert Source.asked() == [asked]

    # A page at or after the first seq held asks for nothing.
    assert {:ok, later} = Client.session_events(client, whole, 50, limit: 3)
    assert {:ok, ^later} = Client.session_events(client, id, 50, limit: 3)
    assert Source.asked() == [asked]
  end

  test "the session's row is a fold of the whole log, fetched back to seq 1 for it", context do
    id = held(context)
    whole = whole(context)
    client = connect(context)

    assert {:ok, row} = Client.call(client, "session.get", %{"session_id" => id})
    assert {:ok, expected} = Client.call(client, "session.get", %{"session_id" => whole})
    assert Source.first(id) == 1
    assert 1 in Source.asked()

    same =
      ~w(workspace profile status failed pending_approvals pending_questions tokens cost created_at last_active_at sensitive)

    assert Map.take(row, same) == Map.take(expected, same)
  end

  test "a page whose earlier part cannot be fetched is refused, not answered from part",
       context do
    id = held(context)
    Source.fail()

    assert {:error, %Error{message: "unavailable"}} =
             Client.session_events(connect(context), id, Source.first(id), limit: 5)

    assert {:error, %Error{message: "unavailable"}} =
             Client.subscribe(connect(context), "session:" <> id, from_seq: 3)
  end

  # -- helpers ----------------------------------------------------------------

  # The recorded log as a reader holds it: from the segment holding its latest checkpoint.
  defp held(context) do
    latest = context.log |> Enum.filter(&(&1["type"] == "checkpoint")) |> List.last()
    first = div(latest["seq"] - 1, @segment) * @segment + 1
    id = new_id("held")
    path = log_path(context, id)
    File.write!(path, Enum.drop(context.lines, first - 1))
    Source.hold(id, path, first)
    id
  end

  defp whole(context) do
    id = new_id("whole")
    File.write!(log_path(context, id), context.lines)
    id
  end

  defp new_id(tag),
    do:
      "20261204T#{System.unique_integer([:positive]) |> rem(1_000_000) |> pad()}-#{String.slice(tag <> "______", 0, 6)}"

  defp log_path(context, id) do
    session_dir = Paths.session_dir(context.workspace, id, context.state_dir)
    File.mkdir_p!(session_dir)
    Path.join(session_dir, "events.jsonl")
  end

  defp pad(n), do: n |> Integer.to_string() |> String.pad_leading(6, "0")

  defp connect(context) do
    {address, port} = Endpoint.connect_args(context.endpoint)

    {:ok, client} =
      Client.connect(
        address: address,
        port: port,
        client_info: %{"name" => "test", "version" => "1"}
      )

    client
  end

  defp collect(count, acc \\ [])
  defp collect(0, acc), do: Enum.reverse(acc)

  defp collect(count, acc) do
    receive do
      {:troupe_event, _topic, _id, %Event{seq: nil}} -> collect(count, acc)
      {:troupe_event, _topic, _id, event} -> collect(count - 1, [event | acc])
    after
      5_000 -> flunk("#{count} more events expected; got #{length(acc)}")
    end
  end
end
