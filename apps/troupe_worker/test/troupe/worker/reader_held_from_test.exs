defmodule Troupe.Worker.ReaderHeldFromTest do
  @moduledoc """
  A reader restores a long session from its latest checkpoint's segment on, and fetches the
  segments before only when a read reaches there (#1194). Against the real durable tier: the
  recorded log `manual` (checkpoints at 33 and 46) sealed in segments of ten (the last
  eleven), and the reader as the core's history source, as a pod configures it. `fetched` is
  the segments the reader read from storage, in the order it read them.
  """

  use Troupe.Worker.SessionCase, async: false

  alias Troupe.Session.{Checkpoint, History}
  alias Troupe.Worker.Plane.Commands
  alias Troupe.Worker.Session.{Reader, Restore}

  @moduletag timeout: 180_000

  @recorded Path.expand(
              Path.join([
                File.cwd!(),
                "..",
                "..",
                "test",
                "fixtures",
                "checkpoints",
                "manual.jsonl"
              ])
            )

  setup context do
    Application.put_env(:troupe_core, :history_source, Reader)
    on_exit(fn -> Application.delete_env(:troupe_core, :history_source) end)

    log =
      @recorded |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)

    {:ok, opened} = Restore.open_context(context.session_id, reading(context))

    # 1-10, 11-20, 21-30, 31-40 and 41-51.
    {first_forty, rest} = Enum.split(log, 40)

    segments =
      (Enum.chunk_every(first_forty, 10) ++ [rest])
      |> Enum.map(fn events ->
        {:ok, segment} =
          Storage.seal_segment(context.store, context.session_id, opened.data_key, %{
            events: events,
            epoch: 1
          })

        segment.key
      end)

    %{log: log, segments: segments, events: Enum.map(log, &Event.from_json/1)}
  end

  test "restores only from the latest checkpoint's segment, and serves the checkpoint from it",
       context do
    [_first, latest] = Enum.filter(context.log, &(&1["type"] == "checkpoint"))
    assert latest["seq"] == 46

    assert {:ok, info} = Reader.open(context.session_id, reading(context, checkpoint_seq: 46))
    assert info.first_seq == 41
    assert info.fetched == [List.last(context.segments)]
    assert info.last_seq == 51
    assert Troupe.first_held(context.session_id) == 41

    # From the checkpoint on: found in what is held, and nothing more fetched.
    assert Troupe.latest_checkpoint(context.session_id).seq == 46
    assert Troupe.replay_from(context.session_id, 45) == Enum.drop(context.events, 45)
    assert fetched(context) == [List.last(context.segments)]
  end

  test "a page before the first seq held fetches back exactly the segments it needs, once",
       context do
    [s1, s2, s3, s4, s5] = context.segments
    assert {:ok, _info} = Reader.open(context.session_id, reading(context, checkpoint_seq: 46))

    whole = fn from, before ->
      Enum.filter(context.events, &(&1.seq > from and &1.seq < before))
    end

    # Five before 41 reads from 34 on: the segment 31-40 and no other.
    assert Troupe.events_before(context.session_id, 41, 5) == History.page(whole, 41, 5)
    assert fetched(context) == [s5, s4]
    assert Troupe.first_held(context.session_id) == 31

    # Asked again, it has them.
    assert Troupe.events_before(context.session_id, 41, 5) == History.page(whole, 41, 5)
    assert fetched(context) == [s5, s4]

    # A fold of everything reaches to seq 1, the three left read in one go, oldest first, and
    # the log is then the whole of it, in order.
    assert Troupe.replay_from(context.session_id, 0) == context.events
    assert fetched(context) == [s5, s4, s1, s2, s3]
    assert Troupe.first_held(context.session_id) == 1
  end

  test "the facts of the checkpoint it starts from and the events after equal the fold of everything",
       context do
    assert {:ok, _info} = Reader.open(context.session_id, reading(context, checkpoint_seq: 46))

    checkpoint = Troupe.latest_checkpoint(context.session_id)
    {:ok, start} = Checkpoint.from_checkpoint(checkpoint)
    after_it = Troupe.replay_from(context.session_id, checkpoint.data["through"])

    assert Checkpoint.facts(Checkpoint.fold_all(after_it, start)) ==
             Checkpoint.facts(Checkpoint.fold_all(context.events))

    assert fetched(context) == [List.last(context.segments)]
  end

  test "the plane's session.read hands the reader the row's checkpoint seq", context do
    Application.put_env(:troupe_worker, :session_defaults, reading(context))
    on_exit(fn -> Application.delete_env(:troupe_worker, :session_defaults) end)

    params = %{
      "session_id" => context.session_id,
      "team" => context.team,
      "epoch" => 1,
      "checkpoint_seq" => 46
    }

    assert {:ok, %{"last_seq" => 51}} = Commands.handle("session.read", params)
    assert Troupe.first_held(context.session_id) == 41
    assert fetched(context) == [List.last(context.segments)]
  end

  test "a row with no checkpoint seq restores everything", context do
    assert {:ok, info} = Reader.open(context.session_id, reading(context))
    assert info.first_seq == 1
    assert info.fetched == context.segments
    assert Troupe.first_held(context.session_id) == 1
    assert Troupe.replay_from(context.session_id, 0) == context.events
    assert fetched(context) == context.segments
  end

  test "a checkpoint seq beyond what storage holds restores everything", context do
    assert {:ok, info} = Reader.open(context.session_id, reading(context, checkpoint_seq: 500))
    assert info.first_seq == 1
    assert info.fetched == context.segments
  end

  test "a log written to since it was restored is not extended, and its reader goes", context do
    assert {:ok, info} = Reader.open(context.session_id, reading(context, checkpoint_seq: 46))
    reader = Reader.whereis(context.session_id)
    path = Restore.log_path(context.session_id, context.workspace, context.state_dir)

    # As an activation that has taken the log over would have.
    File.write!(path, "\n", [:append])
    written = File.read!(path)

    assert Reader.extend(context.session_id, 1) == :ok
    eventually(fn -> not Process.alive?(reader) end, 10_000)
    assert File.read!(path) == written
    assert info.first_seq == 41
  end

  # -- helpers ----------------------------------------------------------------

  defp fetched(context) do
    {:ok, info} = Reader.open(context.session_id, reading(context))
    info.fetched
  end

  defp reading(context, extra \\ []) do
    [
      team: context.team,
      epoch: 1,
      store: context.store,
      state_dir: context.state_dir,
      workspace: context.workspace
    ] ++
      extra
  end
end
