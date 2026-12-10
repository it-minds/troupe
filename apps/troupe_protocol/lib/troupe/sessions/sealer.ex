defmodule Troupe.Sessions.Sealer do
  @moduledoc """
  Gets a session's events into object storage, and says how far it has got.

  One process per active session. It subscribes to the session's events, keeps the
  durable ones, and seals a segment at every turn completion and at least every sixty
  seconds while anything is pending. That interval is the whole of the durability
  promise: losing a pod's disk costs the unsealed tail and nothing else, which is at
  most a minute of events.

  Sealing is upload-then-report, in that order. A segment the plane has been told about
  but that is not in storage would make a rebuild claim history it cannot produce; a
  segment in storage the plane has not heard of is merely un-anchored, and the next
  report fixes it. If the plane is unreachable the sealing carries on and the reports
  queue, because durability must not depend on the plane being up.

  ## Why it lives here

  A worker pod is not the only thing that seals. A daemon sealing a person's private
  session writes the same segments, in the same layout, under the same cipher, to the
  same bucket — and a session sealed by one has to restore on the other. Two
  implementations of that would be two chances to disagree about a byte, so there is
  one, and it sits beside `Storage` and `Cipher` in the protocol rather than inside
  either host.

  Which means it cannot know how events reach it. `:subscribe` is a function of a
  session id that the host passes in — `&Troupe.subscribe/1` from both, today — because
  `troupe_protocol` is what `troupe_core` is built on and cannot call back into it. That
  is not a workaround: what this process is *for* is getting events into storage, and
  where they arrive from is the host's business.

  ## Starting partway

  A sealer started for a session that already has a log — a daemon carrying a private
  session on after it restarted, or sealing for the first time one it made while it could
  not — starts at `:sealed_through`, what storage already has, and takes what the log
  holds after it from `:backfill`, a function of that sequence number. It asks after it
  subscribes, so nothing written between the two is missed, and drops what arrives twice.

  ## When another device has the session

  The plane fences a session at two places, and either refusal means another device
  claimed it at a newer epoch. A write the store refuses as stale, `{:error,
  :stale_version}` from `Storage`, is the first: a daemon's store asks the plane to sign
  each write and names the epoch it holds, so it learns before it writes anything under
  the session's prefix, the segment or the manifest (issue #441, Decision 800). A report
  `:report` answers `{:error, :stale_version}` is the second, for a plane from before that
  signs whatever epoch it is named. Either way the sealer writes and reports nothing
  more, not even on its way down, and stops with `{:shutdown, :stale_version}`, so a host
  restarts it only after a crash (issue #433). A pod's store and reports answer neither,
  so this is a daemon's.
  """

  use GenServer

  alias Troupe.Protocol.Event
  alias Troupe.Sessions.{Context, Snapshot, Storage}

  require Logger

  # The spec's number, and the one the done item measures against: a lost PVC costs at
  # most this much.
  @seal_interval_ms 60_000
  # Snapshots are pure cache, written often enough that a replay is short and rarely
  # enough that writing them is not the cost.
  @snapshot_every 500

  @enforce_keys [:context]
  defstruct [
    :context,
    :timer,
    pending: [],
    sealed_through: 0,
    head_hash: nil,
    segments: [],
    object_bytes: 0,
    report: nil,
    snapshot: nil,
    last_snapshot_at: 0,
    seal_interval_ms: @seal_interval_ms,
    snapshot_every: @snapshot_every,
    # The seq of the latest `checkpoint` sealed, which a report says, so the plane knows
    # the segment a reader of the session may start from.
    checkpoint_seq: nil,
    fenced: false
  ]

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name))
  end

  @doc """
  Seal whatever is pending now, and wait for it. Dormancy and shutdown use this.

  `{:error, :stale_version}` where the plane refused the report, and the sealer has stopped.
  """
  @spec seal_now(GenServer.server(), timeout()) :: {:ok, map()} | {:error, term()}
  def seal_now(server, timeout \\ 60_000), do: GenServer.call(server, :seal_now, timeout)

  @doc """
  Seal what is pending under the key held now, and everything after under `key`, generation
  `version`. How a daemon re-keys a private session forward once an invitation to it is
  taken back: what was sealed before stays under the keys it was sealed under, and what
  follows is under one the person removed is never given. Answers as `seal_now/2` does.
  """
  @spec rekey(GenServer.server(), binary(), pos_integer(), timeout()) ::
          {:ok, map()} | {:error, term()}
  def rekey(server, key, version, timeout \\ 60_000)
      when byte_size(key) == 32 and is_integer(version) and version > 0,
      do: GenServer.call(server, {:rekey, key, version}, timeout)

  @doc """
  How far this session is sealed, for tests, the heartbeat and a daemon's listing.

  A sealer answers between seals, so a listing that must not wait out an upload passes a
  short `timeout` and reads the exit as a seal under way.
  """
  @spec status(GenServer.server(), timeout()) :: map()
  def status(server, timeout \\ 5_000), do: GenServer.call(server, :status, timeout)

  @impl GenServer
  def init(opts) do
    context = Keyword.fetch!(opts, :context)
    Process.set_label("troupe sealer #{context.session_id}")
    # So that a manager going away — cleanly or not — still runs `terminate/2` here and
    # the unsealed tail gets one last chance at object storage.
    Process.flag(:trap_exit, true)

    # How events reach this process. Passed in rather than called, because the protocol
    # cannot reach into core — and because a sealer is about storage, not about where
    # the events came from.
    subscribe = Keyword.get(opts, :subscribe, fn _session_id -> :ok end)
    subscribe.(context.session_id)

    sealed_through = Keyword.get(opts, :sealed_through, 0)

    state = %__MODULE__{
      context: context,
      # Where to send `session.sealed`. A function rather than a pid so a worker with no
      # plane connection — a test, or a plane that is down — simply drops the report and
      # keeps sealing.
      report: Keyword.get(opts, :report, fn _ -> :ok end),
      # How to fold a snapshot. Optional: without one, a restore replays every segment,
      # which is correct but slower.
      snapshot: Keyword.get(opts, :snapshot),
      seal_interval_ms: Keyword.get(opts, :seal_interval_ms, @seal_interval_ms),
      snapshot_every: Keyword.get(opts, :snapshot_every, @snapshot_every),
      sealed_through: sealed_through,
      object_bytes: Keyword.get(opts, :object_bytes, 0),
      # After the subscription, so an event written meanwhile is in the mailbox, and
      # dropped there as one already held.
      pending: opts |> Keyword.get(:backfill, fn _seq -> [] end) |> backfill(sealed_through)
    }

    # What the log held is sealed now rather than at the next turn's end, which for a
    # session nobody is using may be a long way off.
    if state.pending != [], do: send(self(), :interval)

    {:ok, schedule(state)}
  end

  # An event this sealer already holds, from the log it was started with or sealed
  # before, is not sealed twice.
  @impl GenServer
  def handle_info({:troupe_event, _session_id, %Event{seq: seq}}, state)
      when is_integer(seq) and seq <= state.sealed_through do
    {:noreply, state}
  end

  def handle_info(
        {:troupe_event, _session_id, %Event{seq: seq}},
        %{pending: [%Event{seq: held} | _]} = state
      )
      when is_integer(seq) and is_integer(held) and seq <= held do
    {:noreply, state}
  end

  def handle_info({:troupe_event, _session_id, %Event{seq: nil} = event}, state) do
    # Ephemerals are not durable and are never sealed — dropping them is what keeps the
    # object tier the size of the session rather than the size of its typing. They are
    # still read for their timing: the root agent going back to idle is how a turn ends,
    # and that transition is only ever announced ephemerally.
    if turn_complete?(event), do: state |> seal() |> sealed(), else: {:noreply, state}
  end

  def handle_info({:troupe_event, _session_id, %Event{} = event}, state) do
    state = %{state | pending: [event | state.pending]}

    # A turn ending is the natural seal point: everything the model and its tools did is
    # in, and the next thing to happen is a person.
    if turn_complete?(event) do
      state |> seal() |> sealed()
    else
      {:noreply, state}
    end
  end

  def handle_info(:interval, state) do
    state |> seal() |> schedule() |> sealed()
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def handle_call(:seal_now, _from, state) do
    case seal(state) do
      %{fenced: true} = state ->
        {:stop, {:shutdown, :stale_version}, {:error, :stale_version}, state}

      state ->
        {:reply, {:ok, summary(state)}, state}
    end
  end

  def handle_call({:rekey, key, version}, _from, state) do
    case seal(state) do
      %{fenced: true} = state ->
        {:stop, {:shutdown, :stale_version}, {:error, :stale_version}, state}

      # An upload that failed leaves its events pending, and they go under the new key at
      # the next seal: kept from the person removed as well, which is the safe way round.
      state ->
        context = %{state.context | data_key: key, key_version: version}
        state = %{state | context: context}
        {:reply, {:ok, summary(state)}, state}
    end
  end

  def handle_call(:status, _from, state), do: {:reply, summary(state), state}

  @impl GenServer
  def terminate(_reason, state) do
    # A sealer going away with events in hand is the case that costs data, so it takes
    # the chance it has.
    seal(state)
    :ok
  end

  # A crash report prints the state and the last message, and both can hold a session's
  # data key: the context's, and a re-key's new one. Neither is printed, here for a
  # formatter that does not inspect, and by the context's own `Inspect` where one does.
  @impl GenServer
  def format_status(status) do
    status
    |> Map.replace_lazy(:state, fn
      %__MODULE__{context: %Context{} = context} = state ->
        %{state | context: Context.redacted(context)}

      state ->
        state
    end)
    |> Map.replace_lazy(:message, fn
      {:rekey, _key, version} -> {:rekey, :redacted, version}
      message -> message
    end)
  end

  # The durable events after `sealed_through`, oldest first from the host, held newest
  # first like everything else pending.
  defp backfill(read, sealed_through) do
    sealed_through
    |> read.()
    |> Enum.filter(&(is_integer(&1.seq) and &1.seq > sealed_through))
    |> Enum.reverse()
  end

  # After a seal, carry on, or stop where the plane refused a write or the report as stale.
  defp sealed(%__MODULE__{fenced: true} = state), do: {:stop, {:shutdown, :stale_version}, state}
  defp sealed(state), do: {:noreply, state}

  # -- sealing ----------------------------------------------------------------

  # Nothing after a stale refusal: what this device would write now is beside the epoch
  # another device holds.
  defp seal(%__MODULE__{fenced: true} = state), do: state
  defp seal(%__MODULE__{pending: []} = state), do: state

  defp seal(state) do
    events = Enum.reverse(state.pending)
    context = state.context

    attrs = %{
      events: Enum.map(events, &Event.to_json/1),
      epoch: context.epoch,
      first_seq: List.first(events).seq,
      last_seq: List.last(events).seq,
      head_hash: Event.hash(List.last(events))
    }

    case Storage.seal_segment(context.store, context.session_id, context.data_key, attrs) do
      {:ok, segment} ->
        state
        |> record(segment)
        |> checkpointed(events)
        |> write_manifest()
        |> maybe_snapshot()
        |> report(segment)

      # Another device holds the session, and the plane would not sign this write.
      {:error, :stale_version} ->
        %{state | fenced: true}

      # A daemon's store when nobody is linked, or the person signed out: nobody to seal for
      # yet, which is a state and not a fault. Kept, as below, for the link that comes.
      {:error, :unlinked} ->
        Logger.info(
          "troupe: #{context.session_id} is not sealed while nobody is linked; its events are kept"
        )

        state

      {:error, reason} ->
        # Keep them. The next interval tries again, and until it succeeds this session's
        # tail is only on the pod's disk — which is exactly what the seal interval
        # bounds.
        Logger.error("troupe worker: could not seal #{context.session_id}: #{inspect(reason)}")
        state
    end
  end

  defp checkpointed(state, events) do
    case events |> Enum.filter(&(&1.type == "checkpoint")) |> List.last() do
      nil -> state
      %Event{seq: seq} -> %{state | checkpoint_seq: seq}
    end
  end

  defp record(state, segment) do
    %{
      state
      | pending: [],
        sealed_through: segment.last_seq,
        head_hash: segment.head_hash,
        segments: [segment | state.segments],
        object_bytes: state.object_bytes + (segment.bytes || 0)
    }
  end

  # Rewritten on every seal, because it is what a rebuild reads and a rebuild has to
  # find the session where it actually got to. Not where another device claimed the
  # session since the segment went up: the manifest is then the holder's.
  defp write_manifest(state) do
    context = state.context

    context.store
    |> Storage.put_manifest(context.session_id, %{
      kind: Context.kind(context),
      team: Context.team_name(context),
      owner_subject: context.owner_subject,
      profile: context.profile,
      epoch: context.epoch,
      last_seq: state.sealed_through,
      head_hash: state.head_hash,
      key_path: Context.key_path(context),
      object_bytes: state.object_bytes,
      latest_segment: state.segments |> List.first() |> then(& &1.key)
    })
    |> fence(state)
  end

  # A write refused as stale is the plane's fence, as a refused report is; anything else
  # a write answers is the next seal's to put right.
  defp fence({:error, :stale_version}, state), do: %{state | fenced: true}
  defp fence(_written, state), do: state

  defp maybe_snapshot(%__MODULE__{fenced: true} = state), do: state
  defp maybe_snapshot(%__MODULE__{snapshot: nil} = state), do: state

  defp maybe_snapshot(state) do
    if state.sealed_through - state.last_snapshot_at >= state.snapshot_every do
      context = state.context

      case state.snapshot.() do
        {:ok, fold} ->
          # Stamped with the format and the build that computed it, so a later Troupe
          # can tell a fold it can use from one it merely recognises the shape of.
          seq = state.sealed_through
          wrapped = Snapshot.wrap(fold, seq)

          context.store
          |> Storage.put_snapshot(context.session_id, context.data_key, seq, wrapped)
          |> fence(%{state | last_snapshot_at: seq})

        _ ->
          state
      end
    else
      state
    end
  end

  # Upload first, then report. A segment the plane has been told about but that is not
  # in storage would make a rebuild claim history it cannot produce. A report refused as
  # stale is another device holding the session, and the last one this sealer makes; one
  # whose manifest was refused so is not made, since the plane would refuse it too.
  defp report(%__MODULE__{fenced: true} = state, _segment), do: state

  defp report(state, segment) do
    reported =
      state.report.(%{
        "session_id" => state.context.session_id,
        "epoch" => segment.epoch,
        "first_seq" => segment.first_seq,
        "last_seq" => segment.last_seq,
        "head_hash" => segment.head_hash,
        "object_key" => segment.key,
        "bytes" => segment.bytes,
        "object_bytes" => state.object_bytes
      }
      |> then(&if(state.checkpoint_seq, do: Map.put(&1, "checkpoint_seq", state.checkpoint_seq), else: &1)))

    %{state | fenced: reported == {:error, :stale_version}}
  end

  # The root agent coming to rest is a turn ending: everything the model and its tools
  # did is in, and the next thing to happen is a person. Sub-agents coming to rest are
  # not, because a turn can contain a dozen of them and sealing each one would make
  # segments the size of a tool call.
  defp turn_complete?(%Event{type: "agent_done", agent: ["root"]}), do: true

  defp turn_complete?(%Event{type: "agent_state", agent: ["root"], data: %{"state" => at_rest}}) do
    at_rest in ["idle", "done"]
  end

  defp turn_complete?(_event), do: false

  defp schedule(state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    %{state | timer: Process.send_after(self(), :interval, state.seal_interval_ms)}
  end

  defp summary(state) do
    %{
      session_id: state.context.session_id,
      epoch: state.context.epoch,
      sealed_through: state.sealed_through,
      head_hash: state.head_hash,
      pending: length(state.pending),
      segments: length(state.segments),
      object_bytes: state.object_bytes
    }
  end
end
