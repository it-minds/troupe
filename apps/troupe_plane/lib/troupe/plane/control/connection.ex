defmodule Troupe.Plane.Control.Connection do
  @moduledoc """
  One worker's control connection.

  The same JSON-RPC framing as everything else in Troupe, over a socket workers dial.
  What crosses it is presence, the session *index*, usage records, and pushes back the
  other way. **No session content**, ever — a done item looks for a marker string sent
  as session input in captured control-channel traffic, and finding it would mean this
  file is wrong. Memory is not session content: the documents a session reads go down with
  its activation, and the one thing that comes back is an entry an agent was asked to keep
  in its person's own memory (`session.memory.put`), which is that person's from then on,
  or proposed for its team's or the organisation's (`session.memory.propose`), which waits
  for an administrator to accept or decline it. Nor is an artifact an agent publishes for its person (`session.artifact.publish`): the
  page or file they asked to have published, and nothing else of the session's. The other
  way, an artifact a person attaches to a message goes down (`session.artifact.files`), as
  memory does: what they chose to put into their session.
  As a turn begins a pod says which versions its session holds (`session.memory.read`):
  each document's scope, name, version and hash, never its text.

  The first message must be `enrol`, carrying the pod's projected ServiceAccount token.
  Until Kubernetes has said which namespace that token belongs to, the connection has
  no identity and every other method is refused.

  ## TLS, and who may go without it

  The port speaks TLS and plaintext both, told apart by the first byte a client sends: a
  TLS handshake opens with `22`, and a JSON-RPC line with `{`. That one byte is read, and
  handed on: to TLS ahead of the rest of the handshake (`Troupe.Plane.Control.Replay`), or
  to the line reader as the start of its first line. Over TLS the plane serves the
  certificate cert-manager issued for the control Service (`Troupe.Plane.Control.TLS`).

  A registered machine enrols over TLS only. It is the worker that is outside the cluster,
  reaching this port across whatever network the installation routed it through, and its
  secret, unlike a pod's projected token, lasts until somebody rotates it. So an `enrol`
  with a host secret on a plaintext connection is refused with a sentence before the
  secret is looked at, and the worker's own link never sends one without TLS.

  A pod dials with TLS too where the operator gave its namespace the plane's CA, and may
  still enrol in plaintext where it did not: it dials the control Service on the pod
  network, which the chart's NetworkPolicy opens to worker namespaces alone, and its token
  is bound to this plane's audience and expires within the hour. A plane told to take TLS
  only (`:require_tls`, the chart's `plane.controlTls.requireTls`) closes a plaintext
  connection once its first byte says what it is, before anything after it is read.
  """

  use GenServer, restart: :temporary

  alias Troupe.Plane.{
    ActingFor,
    Admin,
    Artifacts,
    Audit,
    Budget,
    Bundles,
    Drain,
    Enrolment,
    Erasure,
    Fleet,
    GitHub,
    Harness,
    Identity,
    Memory,
    Notifications,
    Placement,
    Sessions,
    TeamBudget,
    Tokens,
    Triggers,
    Views
  }

  alias Troupe.Plane.Audit.MCPCalls
  alias Troupe.Plane.Connections.Lease
  alias Troupe.Plane.Control.{Connections, Refusals, Replay, TLS}
  alias Troupe.Plane.Fleet.Bundle
  alias Troupe.Plane.Identity.User
  alias Troupe.Plane.Notifications.Content
  alias Troupe.Plane.Sessions.Session
  alias Troupe.Plane.Triggers.Chain
  alias Troupe.Protocol.{Error, JSONRPC}

  require Logger

  @max_message_bytes 8 * 1024 * 1024
  # Short: this runs on every enrolment, and a pod that cannot answer promptly is
  # better left alone than waited on.
  @index_timeout_ms 10_000
  # How often a pod is asked again what it holds, and how long before a question a
  # session must have been placed for the answer to judge it.
  @index_every_ms 60_000
  @index_grace_ms 60_000
  # A client that opened a handshake and does not finish it is not waited on for longer,
  # and nor is one that connected and says nothing at all.
  @handshake_timeout_ms 10_000

  # The first byte of a TLS record that opens a handshake.
  @tls_handshake 22

  # How often a plaintext connection refused from one address is said in the log.
  @refusal_said_every_ms 60_000

  # How long a pod told of its channel's current version is left to apply it before its
  # heartbeat, still behind, has it told again.
  @retell_bundle_ms 60_000

  @enforce_keys [:socket]
  defstruct [
    :socket,
    :identity,
    :worker,
    :tls_dir,
    :told_bundle,
    require_tls: false,
    transport: :gen_tcp,
    mode: :unknown,
    buffer: "",
    next_id: 1,
    pending: %{},
    verify: nil
  ]

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "Send a request to this worker and wait for its answer."
  @spec request(pid(), String.t(), map(), timeout()) :: {:ok, map()} | {:error, term()}
  def request(pid, method, params \\ %{}, timeout \\ 15_000) do
    GenServer.call(pid, {:request, method, params}, timeout + 1_000)
  end

  @doc "Tell this worker something, without waiting."
  @spec notify(pid(), String.t(), map()) :: :ok
  def notify(pid, method, params \\ %{}), do: GenServer.cast(pid, {:notify, method, params})

  @doc "What this connection is, for tests and diagnostics."
  @spec info(pid()) :: map()
  def info(pid), do: GenServer.call(pid, :info)

  @impl GenServer
  def init(opts) do
    Process.set_label("troupe control connection")

    {:ok,
     %__MODULE__{
       socket: Keyword.fetch!(opts, :socket),
       # Injectable so the tests can drive enrolment without a cluster; in a pod this
       # is a TokenReview against the API server and nothing else. Configuration is the
       # third way in, for a replica started as a whole application rather than as a
       # listener with options — which is what a second node in a failover test is.
       verify: Keyword.get_lazy(opts, :verify, &default_verifier/0),
       # Where the control port's certificate is: the listener's option in a test, the
       # chart's mounted Secret in a pod.
       tls_dir: Keyword.get_lazy(opts, :tls, &TLS.dir/0),
       require_tls: Keyword.get_lazy(opts, :require_tls, &TLS.required?/0)
     }}
  end

  defp default_verifier do
    Application.get_env(:troupe_plane, :enrolment_verifier, &Enrolment.verify/1)
  end

  # The first byte says which this connection is, and is the only one read before that is
  # known: a handshake's goes to TLS ahead of the rest, anything else starts a plaintext
  # line.
  @impl GenServer
  def handle_info(:socket_ready, state) do
    case :gen_tcp.recv(state.socket, 1, @handshake_timeout_ms) do
      {:ok, <<@tls_handshake>> = byte} ->
        case handshake(state, byte) do
          {:ok, state} -> {:noreply, ready(state)}
          :error -> {:stop, :normal, state}
        end

      {:ok, _byte} when state.require_tls ->
        refuse_plaintext(state)
        {:stop, :normal, state}

      {:ok, byte} ->
        {:noreply, ready(%{state | mode: :plaintext, buffer: byte})}

      {:error, reason} ->
        # Closed before it said anything, or silent for too long: nobody to answer.
        Logger.debug("troupe plane: a control connection said nothing (#{inspect(reason)})")
        :gen_tcp.close(state.socket)
        {:stop, :normal, state}
    end
  end

  def handle_info({tag, socket, data}, %{socket: socket} = state) when tag in [:tcp, :ssl] do
    case consume(state.buffer <> data, state) do
      {:ok, state} ->
        :ok = setopts(state, active: :once)
        {:noreply, state}

      {:stop, state} ->
        {:stop, :normal, state}
    end
  end

  def handle_info({tag, socket}, %{socket: socket} = state)
      when tag in [:tcp_closed, :ssl_closed] do
    gone(state)
    {:stop, :normal, state}
  end

  def handle_info({tag, socket, _reason}, %{socket: socket} = state)
      when tag in [:tcp_error, :ssl_error] do
    gone(state)
    {:stop, :normal, state}
  end

  # The pod is asked again what it holds, on this connection's own schedule.
  def handle_info(:index, %{worker: worker} = state) when not is_nil(worker) do
    reconcile_index(worker)
    {:noreply, state}
  end

  def handle_info({:channel_posted, id, answer}, state) do
    case answer do
      {:ok, result} -> write(state, {:result, id, result})
      {:error, error} -> write(state, {:error, id, error})
    end

    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp ready(state) do
    :ok = setopts(state, active: :once)
    state
  end

  # A connection whose first byte opens a TLS handshake, handed to TLS with that byte.
  # Without a certificate there is nothing to answer it with, and it is closed: a worker
  # that asked for TLS is one that would not have sent its credential without it.
  defp handshake(state, read) do
    with {:ok, options} <- TLS.server_options(state.tls_dir),
         {:ok, socket} <- Replay.handshake(state.socket, read, options, @handshake_timeout_ms) do
      {:ok, %{state | socket: socket, transport: :ssl, mode: :tls}}
    else
      {:error, reason} ->
        Logger.warning("troupe plane: refusing a TLS control connection: #{describe_tls(reason)}")
        :gen_tcp.close(state.socket)
        :error
    end
  end

  # Said with where it came from: a pod still dialling in plaintext after TLS was required
  # is one made before the operator gave its namespace the CA, and its address is how
  # somebody finds it. Once a minute per address, with the count of those not said, since
  # such a pod dials again every second or two until it is replaced (`Refusals`).
  defp refuse_plaintext(state) do
    case Refusals.note(address(state), @refusal_said_every_ms) do
      {:log, untold} ->
        Logger.warning(
          "troupe plane: refused a plaintext control connection from #{peer(state)}" <>
            "#{untold_note(untold)}: this plane takes TLS only (the chart's " <>
            "plane.controlTls.requireTls), and a worker dials with TLS when it is given " <>
            "the plane's CA (TROUPE_PLANE_CA_PATH)"
        )

      :quiet ->
        :ok
    end

    :gen_tcp.close(state.socket)
  end

  defp untold_note(0), do: ""
  defp untold_note(untold), do: ", and #{untold} more from that address since the last line"

  defp address(state) do
    case :inet.peername(state.socket) do
      {:ok, {address, _port}} -> address
      {:error, _} -> :unknown
    end
  end

  defp describe_tls(reason) when is_binary(reason), do: reason
  defp describe_tls(reason), do: "the handshake failed (#{inspect(reason)})"

  @impl GenServer
  def handle_call({:request, method, params}, from, state) do
    id = state.next_id

    case write(state, {:request, id, method, params}) do
      :ok -> {:noreply, %{state | next_id: id + 1, pending: Map.put(state.pending, id, from)}}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:info, _from, state) do
    {:reply,
     %{
       identity: state.identity,
       worker: state.worker,
       enrolled?: not is_nil(state.worker),
       tls?: state.mode == :tls
     }, state}
  end

  @impl GenServer
  def handle_cast({:notify, method, params}, state) do
    write(state, {:notification, method, params})
    {:noreply, state}
  end

  @impl GenServer
  def terminate(_reason, state) do
    state.transport.close(state.socket)
    :ok
  end

  # The pod is not there any more, so stop placing sessions on it — now, rather than when
  # its heartbeat lease expires. That was enough when a pod only went away because
  # somebody drained it; the plane scales profiles itself now, so workers come and go on
  # their own and a placeable row for one that has gone is a create that fails with "the
  # pod did not accept the session".
  defp gone(%{worker: nil}), do: :ok

  defp gone(%{worker: worker}) do
    Logger.info("troupe plane: #{worker.namespace}/#{worker.pod_name} disconnected")
    Fleet.disconnected(worker.namespace, worker.pod_name, worker.enrolled_at)
  end

  # -- framing ----------------------------------------------------------------

  defp consume(buffer, state) do
    case String.split(buffer, "\n", parts: 2) do
      [partial] ->
        if byte_size(partial) > @max_message_bytes do
          write(state, {:error, nil, Error.new(:payload_too_large, %{limit: @max_message_bytes})})
          {:stop, state}
        else
          {:ok, %{state | buffer: partial}}
        end

      [line, rest] ->
        case handle_line(String.trim(line), state) do
          {:ok, state} -> consume(rest, state)
          {:stop, state} -> {:stop, state}
        end
    end
  end

  defp handle_line("", state), do: {:ok, state}

  defp handle_line(line, state) do
    case JSONRPC.decode(line) do
      {:ok, message} ->
        handle_message(message, state)

      {:error, %Error{} = error} ->
        write(state, {:error, nil, error})
        {:ok, state}
    end
  end

  # -- messages ---------------------------------------------------------------

  # Before the secret is looked at: which host it is, and whether it is valid, is nothing
  # this connection should learn or answer.
  defp handle_message({:request, id, "enrol", %{"token" => "twh_" <> _}}, %{mode: mode} = state)
       when mode != :tls do
    Logger.warning(
      "troupe plane: refused a registered machine's enrolment on a plaintext connection " <>
        "from #{peer(state)}; its secret crossed the network unencrypted and should be rotated"
    )

    write(state, {:error, id, Error.new(:forbidden, %{reason: plaintext_refusal()})})
    {:stop, state}
  end

  defp handle_message({:request, id, "enrol", params}, %{worker: nil} = state) do
    case enrol(params, state) do
      {:ok, worker, identity} ->
        register(worker)

        # How it came in, too: before TLS is required of pods, this is where somebody sees
        # whether any still dial without it.
        Logger.info(
          "troupe plane: #{worker.namespace}/#{worker.pod_name} enrolled as #{worker.profile} " <>
            if(state.mode == :tls, do: "over TLS", else: "in plaintext")
        )

        # Erasures this pod missed go out with the enrolment answer. It applies them
        # before it serves anything: a pod holding an encrypted cache of a session that
        # no longer exists must not answer a single read from it.
        write(
          state,
          {:result, id,
           %{
             "profile" => worker.profile,
             "worker_id" => worker.id,
             "pending_erasures" => Erasure.pending_for(worker.profile, worker.pod_name)
           }}
        )

        # And the keys the pod verifies session tokens against. Pushed rather than
        # fetched, because the plane is not in the data path of a live session: a pod
        # that had to reach the plane to check a token would make every attach depend on
        # the plane being up, which is exactly what this channel exists to avoid.
        state = push_jwks(%{state | worker: worker, identity: identity})

        reconcile_index(worker)

        # And the bundle it should be running, where the one it enrolled with is not it.
        {:ok, tell_current_bundle(state)}

      {:error, reason} ->
        write(state, {:error, id, error_for(reason)})
        # A connection that failed to enrol has no identity and nothing to say. Closing
        # it is what keeps an unauthenticated socket from sitting there trying again.
        {:stop, state}
    end
  end

  defp handle_message({:request, id, "enrol", _params}, state) do
    write(state, {:error, id, Error.new(:invalid_request, %{reason: "already enrolled"})})
    {:ok, state}
  end

  defp handle_message({:request, id, _method, _params}, %{worker: nil} = state) do
    write(state, {:error, id, Error.new(:not_initialized)})
    {:stop, state}
  end

  # A post to a chat channel can take as long as that tool takes to answer, and this process
  # reads everything else the pod says, so it is made in a task, which sends the answer back
  # here to be written.
  defp handle_message({:request, id, "session.channel.post", params}, state) do
    case poster(params, state) do
      {:ok, post} ->
        connection = self()
        start_post(fn -> send(connection, {:channel_posted, id, post.()}) end)

      {:error, error} ->
        write(state, {:error, id, error})
    end

    {:ok, state}
  end

  defp handle_message({:request, id, method, params}, state) do
    case dispatch(method, params, state) do
      {:ok, result, state} ->
        write(state, {:result, id, result})
        {:ok, state}

      {:error, error, state} ->
        write(state, {:error, id, error})
        {:ok, state}
    end
  end

  defp handle_message({:notification, method, params}, state) do
    case dispatch(method, params, state) do
      {:ok, _result, state} -> {:ok, state}
      {:error, _error, state} -> {:ok, state}
    end
  end

  defp handle_message({:result, id, result}, state), do: {:ok, reply(state, id, {:ok, result})}
  defp handle_message({:error, id, error}, state), do: {:ok, reply(state, id, {:error, error})}

  defp reply(state, id, response) do
    case Map.pop(state.pending, id) do
      {nil, _} -> state
      {from, pending} -> GenServer.reply(from, response) && %{state | pending: pending}
    end
  end

  # -- what a worker may say --------------------------------------------------

  defp dispatch("heartbeat", params, state) do
    attrs = %{
      capacity: params["capacity"] || state.worker.capacity,
      active_sessions: params["active_sessions"] || 0,
      disk_used_bytes: params["disk_used_bytes"] || 0,
      disk_total_bytes: params["disk_total_bytes"] || state.worker.disk_total_bytes,
      # The pod's own cgroup figures, sent only where it has them: one that stops sending
      # them is not left showing its last.
      memory_bytes: figure(params["memory_bytes"]),
      cpu_millicores: figure(params["cpu_millicores"]),
      bundle_hash: params["bundle_hash"],
      version: params["version"],
      # A heartbeat may raise the flag, never lower it: the plane raises it first when
      # it orders a drain, and a heartbeat sent a moment before would otherwise undo
      # that. Lowering is enrolment's job, because only a restarted pod is not draining.
      draining: state.worker.draining or params["draining"] == true
    }

    case Fleet.heartbeat(state.worker, attrs) do
      {:ok, worker} -> {:ok, %{"ok" => true}, tell_current_bundle(%{state | worker: worker})}
      {:error, reason} -> {:error, Error.new(:internal_error, %{reason: inspect(reason)}), state}
    end
  end

  # Metadata only. What the session *said* is not here and never will be.
  defp dispatch("session.index", params, state) do
    for entry <- params["sessions"] || [] do
      Sessions.seal(entry["id"], %{
        last_seq: entry["last_seq"],
        head_hash: entry["head_hash"],
        object_bytes: entry["object_bytes"],
        workspace_bytes: entry["workspace_bytes"]
      })
    end

    {:ok, %{"accepted" => length(params["sessions"] || [])}, state}
  end

  defp dispatch("session.sealed", params, state) do
    case Sessions.record_anchor(params, state.worker) do
      {:ok, _anchor} -> {:ok, %{"ok" => true}, state}
      {:error, :stale_epoch} -> {:error, Error.new(:conflict, %{reason: "stale epoch"}), state}
      {:error, reason} -> {:error, Error.new(:invalid_params, %{reason: inspect(reason)}), state}
    end
  end

  # Lifecycle, not content: what the session is doing, whether it finished and why, how
  # many approvals wait, and what it has cost. Fenced on the epoch in `put_status/2`, so
  # a pod still running an older epoch cannot overwrite what the new one reports.
  defp dispatch("session.status", params, state) do
    case Sessions.put_status(params["session_id"], params) do
      {:ok, _count} ->
        # Sensitive from now on, where the pod says so: written once and audited.
        :ok = Sessions.Sensitive.reported(params["session_id"], params)
        # A run's root's finish, which a pod reports only for a trigger's run: kept on the
        # run's record, which outlives the session.
        :ok = Triggers.record_finish(params["session_id"], params["finish"])
        # The run's counts, before anybody is told how it ended.
        :ok = Triggers.record_actions(params["session_id"], params["actions"])
        announce(params)
        at_rest(params, state)
        {:ok, %{"ok" => true}, state}

      {:error, :stale_epoch} ->
        {:error, Error.new(:conflict, %{reason: "stale epoch"}), state}
    end
  end

  # Lifecycle, not content: a session waited for its person, ended a turn or stopped a
  # loop, as the pod saw it logged. The plane records a delivery for its person here and
  # tries it off this process (`Notifications.Events`); a report from a fenced pod is
  # dropped. A turn or a loop that ended is a trigger's run ending, which its record says.
  defp dispatch("session.lifecycle", params, state) do
    case Notifications.Events.session(params) do
      :ok ->
        :ok = run_ended(params)

        {:ok, %{"ok" => true}, state}

      {:error, :stale_epoch} -> {:error, Error.new(:conflict, %{reason: "stale epoch"}), state}
      {:error, reason} -> {:error, Error.new(:invalid_params, %{reason: inspect(reason)}), state}
    end
  end

  defp dispatch("session.dormant", params, state) do
    session_id = params["session_id"]

    # The slot first, while the row still names this pod: marking it dormant clears the
    # `worker_id` the placement actor gives the slot back by (Decision 690).
    Placement.release(state.worker.profile, session_id)

    # The dormancy report is the last word on the session until it wakes, and carries
    # the same lifecycle fields a `session.status` would. About a session the plane has
    # already parked or erased it changes nothing on the row: the plane stopped it, and
    # the pod is only saying that it has (Decision 697).
    dormant =
      Sessions.dormant(session_id, %{
        last_seq: params["last_seq"],
        head_hash: params["head_hash"],
        object_bytes: params["object_bytes"],
        workspace_bytes: params["workspace_bytes"]
      })

    if match?({:ok, _}, dormant) and Map.has_key?(params, "status"),
      do: Sessions.put_status(session_id, params)

    if match?({:ok, _}, dormant), do: run_asleep(session_id, params)

    # A run that published is where the next run of its trigger starts, once its files are
    # stored.
    if match?({:ok, _}, dormant),
      do: Chain.asleep(session_id, params["workspace_seq"], params["epoch"])

    # Both reservations go back: the slot, above, and the slice of the team's budget. A
    # dormant session spends nothing, and a fleet of triggers whose slices were held
    # through dormancy would pin a team's budget with sessions that are not running.
    release_budget(session_id)
    {:ok, %{"ok" => true}, state}
  end

  # A pod that could not put a session's tree back and says the directory it was
  # recorded in is gone. Not a storage blip worth another try: the session is parked
  # read-only — history readable, nothing activates it again — rather than every client
  # that opens it meeting the same failure (Decision 661). Fenced on the epoch like a
  # status report, and the slot and the budget slice go back as they do at dormancy.
  defp dispatch("session.unrestorable", params, state) do
    session_id = params["session_id"]

    case Sessions.unrestorable(session_id, params["epoch"]) do
      # Released after the fence rather than before it, so a pod on a stale epoch cannot
      # give back a slot a newer one holds. The row is off its pod by now, so the release
      # counts the profile again to find it.
      {:ok, _count} ->
        Placement.release(state.worker.profile, session_id)
        release_budget(session_id)
        {:ok, %{"ok" => true}, state}

      {:error, :stale_epoch} ->
        {:error, Error.new(:conflict, %{reason: "stale epoch"}), state}
    end
  end

  # How far a pod has got with the drain the plane asked of it: the sessions it has left,
  # and the one in hand. Handed to whichever replica is waiting on that drain, which is
  # how a drain that takes longer than its timeout is waited for and not given up on.
  defp dispatch("drain.progress", params, state) do
    Drain.progress(state.worker, params)
    {:ok, %{"ok" => true}, state}
  end

  # A pod confirming it has carried an erasure out on its own disk.
  defp dispatch("session.erased", params, state) do
    Erasure.applied(params["session_id"], state.worker.pod_name)
    {:ok, %{"ok" => true}, state}
  end

  defp dispatch("usage.record", params, state) do
    session = Sessions.get(params["session_id"])

    attrs = %{
      session_id: params["session_id"],
      owner_subject: params["owner_subject"] || (session && session.owner_subject),
      model: params["model"],
      input_tokens: params["input_tokens"] || 0,
      output_tokens: params["output_tokens"] || 0,
      cost_micros: params["cost_micros"] || 0,
      priced: priced?(params),
      gateway_request_id: params["gateway_request_id"]
    }

    case session && session.team_id do
      nil -> {:ok, %{"recorded" => false, "reason" => "no team"}, state}
      team_id -> record_usage(team_id, attrs, state)
    end
  end

  # What a session's model calls cost, as a batch, with the watermark in the answer.
  #
  # The pod holds these in a table it may lose, so the reply is the contract: the
  # sequence the ledger has now recorded for this session, which is what the pod deletes
  # up to and folds forward from. A record already in the ledger counts towards it —
  # a duplicate is a success, and a watermark that refused to move past one would ask
  # the pod to send it forever.
  defp dispatch("usage.batch", params, state) do
    with %{} = session <- Sessions.get(params["session_id"]),
         team_id when is_binary(team_id) <- session.team_id,
         {:ok, records} <- usage_records(session, params["records"]) do
      case TeamBudget.record_batch(team_id, records) do
        {:ok, tally} ->
          usage_seq = Sessions.advance_usage_seq(session.id, tally.seq)

          {:ok,
           %{
             "recorded" => tally.recorded,
             "duplicates" => tally.duplicates,
             "usage_seq" => usage_seq
           }, state}

        {:error, reason} ->
          {:error, Error.new(:invalid_params, %{reason: inspect(reason)}), state}
      end
    else
      nil ->
        # No session, or no team: nothing to charge and nothing for the pod to keep
        # sending. The watermark it gets back is the one it sent, so it stops.
        {:ok, %{"recorded" => 0, "duplicates" => 0, "usage_seq" => high_seq(params)}, state}

      {:error, reason} ->
        {:error, Error.new(:invalid_params, %{reason: reason}), state}
    end
  end

  # A pod fetching a bundle: by hash, which is what `config.updated` announced and what
  # the pod verifies the document against before materialising it, or by channel and
  # version for a session pinned to one the pod has never been told about. The document
  # is configuration an admin published, not session content, so it may cross here.
  # An assertion a pod exchanges for the key-manager token of a session's *owner*.
  #
  # Asked for rather than pushed, because the token it buys is short-lived and a session
  # can outlive it: a pod that had been handed one at activation would lose its person's
  # credentials twenty minutes in and have no way to ask for another. The plane is the
  # only thing that can sign one, so this is the only way to ask.
  #
  # The subject is **not** the pod's to choose. It is read from the session row, so a pod
  # asking for a session it is not holding — or naming somebody else — gets the owner of
  # the session it actually has, or nothing. The answer names the owner's name at the key
  # manager, which the assertion is for and the pod reads their slots under: the subject
  # the pod was given at activation is not it once they have been moved to another claim
  # (Decision 755).
  defp dispatch("kms.assertion", params, state) do
    case session_of(params["session_id"], state.worker) do
      %Session{owner_subject: owner} when is_binary(owner) ->
        mint_for(owner, state)

      nil ->
        {:error, Error.new(:not_found, %{session_id: params["session_id"]}), state}
    end
  end

  # An assertion telling one of the profile's MCP servers who a call in a session's turn is
  # for (`Troupe.Plane.ActingFor`), for a session this pod holds. The pod names the server
  # and the person whose input started the turn; whom the assertion names is the plane's
  # to decide from its rows, and the server's URL and the system's subject are the
  # profile's. `{none}` where nobody is named.
  defp dispatch("mcp.acting_for", params, state) do
    server = params["server"]
    actor = if is_binary(params["actor"]), do: params["actor"]

    case session_of(params["session_id"], state.worker) do
      nil ->
        {:error, Error.new(:not_found, %{session_id: params["session_id"]}), state}

      %Session{} when not is_binary(server) or server == "" ->
        {:error, Error.new(:invalid_params, %{field: "server", reason: "a server's name"}), state}

      %Session{} = session ->
        case ActingFor.issue(session, server, actor, "worker:#{state.worker.pod_name}") do
          {:ok, answer} -> {:ok, answer, state}
          {:error, error} -> {:error, error, state}
        end
    end
  end

  # One slot of the owner's, lent to a run of their own trigger for one use
  # (`Troupe.Plane.Connections.Lease`), for a session this pod holds. The pod names the
  # server; whose slot it is and whether it is lent at all is the plane's from its rows.
  defp dispatch("connection.lease", params, state) do
    server = params["server"]
    use = if params["use"] == "list", do: "list", else: "call"

    case session_of(params["session_id"], state.worker) do
      nil ->
        {:error, Error.new(:not_found, %{session_id: params["session_id"]}), state}

      %Session{} when not is_binary(server) or server == "" ->
        {:error, Error.new(:invalid_params, %{field: "server", reason: "a server's name"}), state}

      %Session{} = session ->
        case Lease.issue(session, server, use, "worker:#{state.worker.pod_name}") do
          {:ok, answer} -> {:ok, answer, state}
          {:error, error} -> {:error, error, state}
        end
    end
  end

  # A GitHub installation token for the repository a session was created with, and where
  # to clone it from.
  #
  # Asked for rather than pushed, as the key-manager assertion above is: a token lives an
  # hour, and a session that was handed one at activation would have no way to get the
  # next. The repository is read off the row, so a pod can ask only about a session it
  # holds and only for that session's repository; the URL is the plane's, built from the
  # App's own. A session whose owner has been deactivated gets none, as it gets no
  # assertion. Every token is in the audit trail, by session, repository and expiry, and
  # the token itself is in the answer and nowhere else.
  #
  # `access: "write"` asks for the fix loop's token rather than the clone's: what the
  # session's worker profile grants, which the plane reads from the profile, not the pod.
  # `repository` (`owner/name`) names which of the session's repositories, where it holds
  # several; each token is for that one alone and is audited under its name.
  defp dispatch("git.credential", params, state) do
    case {session_of(params["session_id"], state.worker), access(params["access"])} do
      {_session, :error} ->
        {:error, Error.new(:invalid_params, %{reason: "access is read or write"}), state}

      {%Session{repository: %{}} = session, access} ->
        git_credential(session, access, params["repository"], state)

      {%Session{}, _access} ->
        {:error,
         Error.new(:not_found, %{
           session_id: params["session_id"],
           reason: GitHub.explain(:no_repository)
         }), state}

      {nil, _access} ->
        {:error, Error.new(:not_found, %{session_id: params["session_id"]}), state}
    end
  end

  # What a session did on GitHub, as its pod reports each step of the fix loop: the
  # commit its clone started from, a push, its draft pull request, a CI round. Metadata
  # only; the plane checks it against the session's own repository and branch, keeps it on
  # the row and audits it, and answers the record as it now is. Asked with no change, it
  # answers the record, which is how a pod that has just activated the session learns it.
  # Beside it, who the session's commits are made for (`requested_by`), from the plane's
  # rows, which the pod's push names in a trailer.
  defp dispatch("github.record", params, state) do
    case session_of(params["session_id"], state.worker) do
      %Session{repository: %{}} = session ->
        changes = Map.drop(params, ["session_id"])

        case GitHub.record(session, changes, "worker:#{state.worker.pod_name}") do
          {:ok, %{github: github, stopped_now: stopped_now}} ->
            {:ok,
             %{
               "github" => github,
               "stopped_now" => stopped_now,
               "requested_by" => GitHub.requested_by(session)
             }, state}

          {:error, reason} ->
            {:error, Error.new(:invalid_params, %{reason: GitHub.explain(reason)}), state}
        end

      %Session{} ->
        {:error,
         Error.new(:not_found, %{
           session_id: params["session_id"],
           reason: GitHub.explain(:no_repository)
         }), state}

      nil ->
        {:error, Error.new(:not_found, %{session_id: params["session_id"]}), state}
    end
  end

  # An agent of a session on this pod adding one entry to its owner's own memory
  # (`remember` to `me`). The one level an agent may write: the organisation's, a team's
  # and a profile's are read-only to every agent, and a pod asking to write one is refused
  # whoever asks. Whose memory is read off the session row, as the key manager's subject is,
  # so a pod can add only to the owner of a session it holds, and only an entry at the end of
  # a topic's section (`topic`, `Notes` for none), never the document in place of what is
  # there. The text is the person's memory, which reaches this pod anyway with every
  # activation.
  defp dispatch("session.memory.put", params, state) do
    with {:scope, "user"} <- {:scope, params["scope"] || "user"},
         %Session{} = session <- session_of(params["session_id"], state.worker),
         :ok <- at_epoch(session, params["epoch"]),
         {:owner, %User{active: true} = owner} <- {:owner, Identity.get_user(session.owner_subject)} do
      case Memory.append_own(owner, params["append"], [session: session.id, topic: params["topic"]] ++ agent_of(params)) do
        {:ok, saved} ->
          {:ok,
           %{
             "entry" => saved.entry,
             "topic" => saved.topic,
             "changed" => saved.changes != %{},
             "version" => Memory.own(owner)["version"]
           }, state}

        {:error, {:full, bytes}} ->
          {:error,
           Error.new(:invalid_params, %{
             full: true,
             reason:
               "the person's memory is full: with this entry it would be #{bytes} bytes, past " <>
                 "the #{Troupe.Protocol.Memory.max_bytes()} a document holds; they make room with `troupe memory --edit`"
           }), state}

        {:error, reason} ->
          {:error, Error.new(:invalid_params, %{reason: own_reason(reason)}), state}
      end
    else
      {:scope, scope} ->
        {:error,
         Error.new(:forbidden, %{
           scope: scope,
           reason:
             "an agent writes only its person's own memory: the organisation's, a team's and " <>
               "a profile's are read-only to agents: an administrator changes them on the " <>
               "console's Oversee → Memory, and an agent may propose an entry for a " <>
               "team's or the organisation's (session.memory.propose) for one to review"
         }), state}

      :stale_epoch ->
        {:error, Error.new(:conflict, %{reason: "stale epoch"}), state}

      {:owner, %User{}} ->
        {:error, Error.new(:forbidden, %{reason: "the session's owner is deactivated"}), state}

      {:owner, nil} ->
        {:error, Error.new(:forbidden, %{reason: "the session's owner has no memory of their own"}), state}

      nil ->
        {:error, Error.new(:not_found, %{session_id: params["session_id"]}), state}
    end
  end

  # An agent of a session on this pod proposing one entry for its team's memory or the
  # organisation's (`remember` to `team` or `organisation`): kept for an administrator to
  # accept or decline, written into no document. The team is the session's own, read off its
  # row as its owner is, so a pod proposes only for the team a session it holds runs in.
  defp dispatch("session.memory.propose", params, state) do
    with %Session{} = session <- session_of(params["session_id"], state.worker),
         :ok <- at_epoch(session, params["epoch"]),
         {:owner, %User{active: true} = owner} <- {:owner, Identity.get_user(session.owner_subject)},
         {:ok, scope, team} <- proposal_level(params["scope"], session) do
      opts =
        [session: session.id, topic: params["topic"], where: "pod", profile: session.profile] ++
          agent_of(params)

      case Memory.Proposals.propose(owner, scope, team, params["append"], opts) do
        {:ok, proposal} ->
          {:ok, Memory.Proposals.json(proposal), state}

        {:error, :off} ->
          {:error, Error.new(:forbidden, %{reason: Memory.Proposals.off_reason()}), state}

        {:error, {:off, profile}} ->
          {:error, Error.new(:forbidden, %{reason: Memory.Proposals.off_reason(profile)}), state}

        {:error, :throwaway} ->
          {:error, Error.new(:forbidden, %{reason: Memory.Proposals.throwaway_reason()}), state}

        {:error, :sensitive} ->
          {:error, Error.new(:forbidden, %{reason: Memory.Proposals.sensitive_reason()}), state}

        {:error, reason} ->
          {:error, Error.new(:invalid_params, %{reason: own_reason(reason)}), state}
      end
    else
      {:error, %Error{} = error} ->
        {:error, error, state}

      :stale_epoch ->
        {:error, Error.new(:conflict, %{reason: "stale epoch"}), state}

      {:owner, _not_active} ->
        {:error, Error.new(:forbidden, %{reason: "the session's owner cannot propose: they have no active account"}), state}

      nil ->
        {:error, Error.new(:not_found, %{session_id: params["session_id"]}), state}
    end
  end

  # Whether a session on this pod may propose something to its owner, as its root comes to
  # rest (`Troupe.Plane.Proposals.check/2`): the team, the owner and what they said before
  # are read off the session's row, as for its memory, so a pod asks only about a session
  # it holds. The draft is read and not kept: what is kept is the owner's yes, later.
  defp dispatch("session.proposal.check", params, state) do
    with %Session{} = session <- session_of(params["session_id"], state.worker),
         :ok <- at_epoch(session, params["epoch"]),
         %{} = proposal <- params["proposal"] do
      {:ok, Troupe.Plane.Proposals.check(session, proposal), state}
    else
      :stale_epoch -> {:error, Error.new(:conflict, %{reason: "stale epoch"}), state}
      nil -> {:error, Error.new(:not_found, %{session_id: params["session_id"]}), state}
      _unshaped -> {:error, Error.new(:invalid_params, %{reason: "proposal is an object"}), state}
    end
  end

  # The owner's never for a proposal of a session on this pod, kept for them.
  defp dispatch("session.proposal.never", params, state) do
    with %Session{} = session <- session_of(params["session_id"], state.worker),
         :ok <- at_epoch(session, params["epoch"]) do
      case Troupe.Plane.Proposals.never(session, params["kind"], params["key"]) do
        :ok -> {:ok, %{"kept" => true}, state}
        {:error, %Error{} = error} -> {:error, error, state}
      end
    else
      :stale_epoch -> {:error, Error.new(:conflict, %{reason: "stale epoch"}), state}
      nil -> {:error, Error.new(:not_found, %{session_id: params["session_id"]}), state}
    end
  end

  # What happened to a proposal of a session on this pod, made or answered later or never,
  # for the audit trail under the session; whose it is is read off the session's row.
  defp dispatch("session.proposal.record", params, state) do
    with %Session{} = session <- session_of(params["session_id"], state.worker),
         :ok <- at_epoch(session, params["epoch"]) do
      case Troupe.Plane.Proposals.record(session, params) do
        :ok -> {:ok, %{"recorded" => true}, state}
        {:error, %Error{} = error} -> {:error, error, state}
      end
    else
      :stale_epoch -> {:error, Error.new(:conflict, %{reason: "stale epoch"}), state}
      nil -> {:error, Error.new(:not_found, %{session_id: params["session_id"]}), state}
    end
  end

  # What the gate on this pod decided about a session's MCP tool calls in one turn: one
  # audit row each in the owner's name, with the server, the tool, the verdict and when, and
  # never the arguments or the result, which stay in the session's log. A pod reports only
  # for a session it holds, as it writes memory only for one; no epoch, since a call a pod
  # made before it was fenced was still made.
  defp dispatch("session.mcp_calls", params, state) do
    case session_of(params["session_id"], state.worker) do
      %Session{} = session -> {:ok, MCPCalls.record(session, params), state}
      nil -> {:error, Error.new(:not_found, %{session_id: params["session_id"]}), state}
    end
  end

  # An agent of a session on this pod publishing an artifact (`publish_artifact`) for the
  # session's owner. As for the owner's memory, whose it is is read off the session row, so
  # a pod publishes only for the person whose session it holds, counted against the
  # session's team and recorded with its profile; what it may publish, and to whom, is that
  # person's, as `artifact.publish` checks it for them. What crosses is the artifact itself,
  # which its person asked for published, and nothing else of the session's.
  defp dispatch("session.artifact.publish", params, state) do
    with %Session{} = session <- session_of(params["session_id"], state.worker),
         :ok <- at_epoch(session, params["epoch"]),
         {:owner, %User{active: true} = owner} <- {:owner, Identity.get_user(session.owner_subject)} do
      artifact =
        publish_artifact(session, owner, Map.drop(params, ["session_id", "epoch", "agent"]),
          session: session,
          agent: params["agent"],
          platform_admin?: Admin.actor_for(owner).role == :platform_admin
        )

      case artifact do
        {:ok, published} -> {:ok, with_view(published, session, owner), state}
        {:error, %Error{} = error} -> {:error, error, state}
      end
    else
      refused -> pod_artifact_refusal(refused, params, state)
    end
  end

  # A tool call on this pod whose tool names a `ui://` resource: the resource the pod read
  # from the server, kept as a view of the session (`Views.publish/2`) for its clients to
  # frame. What crosses is the server's page, which the session asked for, and the call's
  # names; never the call's arguments or its result.
  defp dispatch("session.view.publish", params, state) do
    with %Session{} = session <- session_of(params["session_id"], state.worker),
         :ok <- at_epoch(session, params["epoch"]) do
      case Views.publish(session, Map.drop(params, ["session_id", "epoch"])) do
        {:ok, view} -> {:ok, view, state}
        {:error, %Error{} = error} -> {:error, error, state}
      end
    else
      :stale_epoch -> {:error, Error.new(:conflict, %{reason: "stale epoch"}), state}
      nil -> {:error, Error.new(:not_found, %{session_id: params["session_id"]}), state}
    end
  end

  # What the gate of a publication on this pod shows before it asks, for the session's
  # owner: for a new version (`id`), who reads that artifact now, in words, where the
  # owner owns it; for a new one, the teams granted the session's profile, which it is
  # given by default. Names of teams, and words of who reads one artifact of the owner's
  # own, and nothing else.
  defp dispatch("session.artifact.about", params, state) do
    with %Session{} = session <- session_of(params["session_id"], state.worker),
         :ok <- at_epoch(session, params["epoch"]),
         {:owner, %User{active: true} = owner} <- {:owner, Identity.get_user(session.owner_subject)} do
      {:ok, publication_about(params["id"], session, owner), state}
    else
      refused -> pod_artifact_refusal(refused, params, state)
    end
  end

  # An agent of a session on this pod reading or saving an artifact's shared state
  # (`artifact_state`), as the session's owner: with `document`, a save over `version`,
  # compare-and-set; without, a read. What the owner may open, and nothing else.
  defp dispatch("session.artifact.state", params, state) do
    with %Session{} = session <- session_of(params["session_id"], state.worker),
         :ok <- at_epoch(session, params["epoch"]),
         {:owner, %User{active: true} = owner} <- {:owner, Identity.get_user(session.owner_subject)},
         {:ok, id} <- artifact_id(params["artifact"]) do
      admin? = Admin.actor_for(owner).role == :platform_admin

      answer =
        if Map.has_key?(params, "document"),
          do: Artifacts.put_state(id, owner, params["document"], params["version"], platform_admin?: admin?),
          else: Artifacts.state(id, owner, platform_admin?: admin?)

      case answer do
        {:ok, row} -> {:ok, row, state}
        {:error, %Error{} = error} -> {:error, error, state}
      end
    else
      {:error, %Error{} = error} -> {:error, error, state}
      refused -> pod_artifact_refusal(refused, params, state)
    end
  end

  # The files of a version too large for one message, sent to the object store first: an
  # upload handle for the session's owner, which `session.artifact.publish` then names.
  defp dispatch("session.artifact.upload.begin", params, state) do
    with %Session{} = session <- session_of(params["session_id"], state.worker),
         :ok <- at_epoch(session, params["epoch"]),
         {:owner, %User{active: true} = owner} <- {:owner, Identity.get_user(session.owner_subject)} do
      case Artifacts.begin_upload(owner, %{"files" => params["files"]}) do
        {:ok, upload} -> {:ok, upload, state}
        {:error, %Error{} = error} -> {:error, error, state}
      end
    else
      refused -> pod_artifact_refusal(refused, params, state)
    end
  end

  # A person attaching one of their artifacts to a message in a session on this pod
  # (`fs.upload` with `artifact`): the files go down to the pod, which writes them into the
  # session's workspace, so they never pass through the person's client. The pod names who
  # asked; the plane reads the artifact as them, and only for a person who may steer the
  # session, so a pod can fetch nothing for someone who has not joined one of its sessions.
  # What crosses is what that person chose to put into the session, as memory goes down
  # with an activation, and nothing of the session's comes back.
  defp dispatch("session.artifact.files", params, state) do
    with %Session{} = session <- session_of(params["session_id"], state.worker),
         :ok <- at_epoch(session, params["epoch"]),
         {:person, %User{active: true} = person} <- {:person, person_of(params["subject"])},
         {:steers, true} <- {:steers, Sessions.role_for(person, session) in [:admin, :control]},
         {:ok, id} <- artifact_id(params["artifact"]) do
      answer =
        Artifacts.files(id, person, Map.take(params, ~w(version path)),
          platform_admin?: Admin.actor_for(person).role == :platform_admin
        )

      case answer do
        {:ok, files} ->
          {:ok, _event} =
            Audit.record(person.subject, "artifact.attach", id, %{
              "session_id" => session.id,
              "version" => files["version"],
              "files" => length(files["files"])
            })

          {:ok, files, state}

        {:error, %Error{} = error} ->
          {:error, error, state}
      end
    else
      {:person, _none} ->
        {:error, Error.new(:forbidden, %{reason: "who asked is not an active person of this plane"}), state}

      {:steers, false} ->
        {:error, Error.new(:forbidden, %{reason: "who asked does not steer this session"}), state}

      {:error, %Error{} = error} ->
        {:error, error, state}

      refused ->
        pod_artifact_refusal(refused, params, state)
    end
  end

  # A session on this pod beginning a turn says which memory documents it holds, by scope,
  # name, version and hash and never their text. The plane keeps that as what the turn runs
  # under and, where the session is behind the versions in force, answers with them, for the
  # pod to give the session before the turn starts: a `session.memory` lost between two
  # turns leaves no turn on the versions before it. The same ask names the bundle the turn
  # runs with (`bundle: {version, hash}`), kept on the session's row as what its last turn
  # had; a session pinned to nothing names none.
  defp dispatch("session.memory.read", params, state) do
    with %Session{} = session <- session_of(params["session_id"], state.worker),
         :ok <- at_epoch(session, params["epoch"]) do
      :ok = Sessions.Toolkit.turn(session, params["bundle"])

      case Memory.turn(session, params["documents"]) do
        {:current, _documents} -> {:ok, %{"session_id" => session.id, "current" => true}, state}
        {:behind, documents} -> {:ok, %{"session_id" => session.id, "current" => false, "memory" => documents}, state}
      end
    else
      :stale_epoch -> {:error, Error.new(:conflict, %{reason: "stale epoch"}), state}
      nil -> {:error, Error.new(:not_found, %{session_id: params["session_id"]}), state}
    end
  end

  defp dispatch("bundle.fetch", params, state) do
    case fetch_bundle(params, state.worker) do
      %Bundle{} = bundle ->
        {:ok,
         %{
           "content" => bundle.content,
           "hash" => bundle.hash,
           "channel" => bundle.channel,
           "version" => bundle.version
         }, state}

      nil ->
        asked = Map.take(params, ~w(hash channel version))
        {:error, Error.new(:not_found, %{reason: "no such bundle", asked: asked}), state}
    end
  end

  defp dispatch(method, _params, state) do
    {:error, Error.new(:method_not_found, %{method: method}), state}
  end

  # Supervised where the plane runs one; a test that starts no application gets a task of
  # its own, which is the same work without the supervisor.
  defp start_post(post) do
    case Process.whereis(Troupe.Plane.Notifications.Tasks) do
      nil -> Task.start(post)
      supervisor -> Task.Supervisor.start_child(supervisor, post)
    end
  end

  # An agent of a session on this pod posting to a channel (`post_to_channel`). As for an
  # artifact, whose it is, and which team's, is read off the session row; what the channel
  # takes, and whether this session may post to it, is checked there (`Content.post/2`).
  defp poster(params, state) do
    with %Session{} = session <- session_of(params["session_id"], state.worker),
         :ok <- at_epoch(session, params["epoch"]) do
      caller = %{
        owner: Identity.get_user(session.owner_subject),
        session: session,
        session_id: session.id,
        via: "pod"
      }

      {:ok, fn -> Content.post(caller, params) end}
    else
      :stale_epoch -> {:error, Error.new(:conflict, %{reason: "stale epoch"})}
      nil -> {:error, Error.new(:not_found, %{session_id: params["session_id"]})}
    end
  end

  # What a run's session says of itself as it goes to sleep: the calls it made, and, where
  # its prompt was never run, that the run failed for it, which its people are told.
  defp run_asleep(session_id, params) do
    :ok = Triggers.record_actions(session_id, params["actions"])

    if params["never_ran"] == true and Triggers.never_ran(session_id),
      do: Task.start(fn -> Triggers.announce(session_id) end)

    :ok
  end

  # A turn or a loop the root ended is the end of a trigger's run, where the session is one.
  defp run_ended(%{"event" => "turn_ended", "session_id" => id} = params),
    do: Triggers.turn_ended(id, params["reason"])

  defp run_ended(%{"event" => "loop_stopped", "session_id" => id} = params),
    do: Triggers.loop_stopped(id, params["reason"], params["done_limit"])

  defp run_ended(_params), do: :ok

  # A trigger's run has ended, so whoever asked to be told is told. Off this process and
  # unsupervised on purpose: a pod reporting that a session finished must not wait on
  # somebody else's HTTP server, and a notification lost because the node went down is a
  # better outcome than a status report that did not land because one was in flight.
  #
  # Ended is done, interrupted, or a turn the harness stopped: the root is at rest after
  # that, and nothing goes on until somebody says so (Decision 750).
  defp announce(%{"session_id" => session_id} = params) when is_binary(session_id) do
    if params["status"] in ["done", "interrupted"] or is_binary(params["failed_reason"]),
      do: Task.start(fn -> Triggers.announce(session_id, params["done_limit"]) end)

    :ok
  end

  defp announce(_params), do: :ok

  # At rest, a session owed a raise on a pod behind its profile moves to a current pod: the
  # harness's to decide, off this process.
  defp at_rest(%{"session_id" => session_id, "status" => status}, %{worker: %{id: worker_id}})
       when is_binary(session_id) and status in ["idle", "done", "interrupted"],
       do: Harness.at_rest(session_id, worker_id)

  defp at_rest(_params, _state), do: :ok

  # A person the identity provider has deactivated stops being able to lend their
  # credentials to a pod, and this is where that takes effect. It matters more here than
  # at the harness: a running session needs nobody to sign in, so refusing a deprovisioned
  # person at the front door would leave their credentials reachable for as long as
  # anything they started kept running. The pod's existing key-manager token outlives this
  # by its own lease and no longer.
  #
  # The session is not stopped. What it may still do is the session's question — its
  # history is the team's, and a person leaving is not a reason to lose it — and what it
  # may do *as them* is this one.
  defp mint_for(owner, state) do
    case Identity.get_user(owner) do
      %User{active: false} ->
        {:error, Error.new(:forbidden, %{reason: "the session's owner is deactivated"}), state}

      # An owner the plane has no person for is named by their subject, as everybody was.
      user ->
        name = if user, do: User.kms_name(user), else: owner

        case Tokens.mint_kms_assertion(name) do
          {:ok, assertion, claims} ->
            {:ok,
             %{
               "assertion" => assertion,
               "expires_at" => claims["exp"],
               "key_manager" => %{"name" => name}
             }, state}

          {:error, reason} ->
            {:error, Error.new(:unavailable, %{reason: inspect(reason)}), state}
        end
    end
  end

  defp access(nil), do: :read
  defp access("read"), do: :read
  defp access("write"), do: :write
  defp access(_other), do: :error

  defp git_credential(%Session{} = session, access, repository, state) do
    case Identity.get_user(session.owner_subject) do
      %User{active: false} ->
        {:error, Error.new(:forbidden, %{reason: "the session's owner is deactivated"}), state}

      _user ->
        case GitHub.credential(session, access: access, repository: repository) do
          {:ok, credential} ->
            {:ok, _} =
              Audit.record(
                "worker:#{state.worker.pod_name}",
                "github.token",
                credential["repository"],
                %{
                  "session_id" => session.id,
                  "installation_id" => credential["installation_id"],
                  "permissions" => credential["permissions"],
                  "expires_at" => credential["expires_at"]
                },
                on_behalf_of: session.owner_subject
              )

            {:ok, Map.drop(credential, ["installation_id"]), state}

          {:error, reason} ->
            Logger.warning(
              "troupe plane: no GitHub token for #{session.id}: #{GitHub.explain(reason)}"
            )

            {:error, Error.new(:unavailable, %{reason: GitHub.explain(reason)}), state}
        end
    end
  end

  # A pod may ask about the sessions it is holding and no others. Enrolment decided which
  # pod this is; the index decides which sessions are its.
  # A page the agent published with the bridge's manifest is a view of the session too
  # (`Views.from_artifact/3`), which its client frames with the bridge beside the call.
  defp with_view(published, session, owner) do
    case Views.from_artifact(session, owner, published) do
      nil -> published
      view -> Map.put(published, "view", view)
    end
  end

  defp session_of(session_id, worker) when is_binary(session_id) do
    case Sessions.get(session_id) do
      %Session{worker_id: held} = session when held == worker.id -> session
      _other -> nil
    end
  end

  defp session_of(_session_id, _worker), do: nil

  defp person_of(subject) when is_binary(subject) and subject != "", do: Identity.get_user(subject)
  defp person_of(_subject), do: nil

  defp artifact_id(id) when is_binary(id) and id != "", do: {:ok, id}
  defp artifact_id(_id), do: {:error, Error.new(:invalid_params, %{field: "artifact", reason: "an artifact's id"})}

  # Why a pod's artifact call for a session was refused before anything was looked at.
  defp pod_artifact_refusal(:stale_epoch, _params, state),
    do: {:error, Error.new(:conflict, %{reason: "stale epoch"}), state}

  defp pod_artifact_refusal({:owner, _gone}, _params, state),
    do: {:error, Error.new(:forbidden, %{reason: "the session's owner is deactivated"}), state}

  defp pod_artifact_refusal(nil, params, state),
    do: {:error, Error.new(:not_found, %{session_id: params["session_id"]}), state}

  # A new version's readers in words, where the session's owner owns it, else nothing; a new
  # one's default teams, those granted the session's profile.
  defp publication_about(id, _session, owner) when is_binary(id) do
    case Artifacts.access(id, owner) do
      {:ok, access} -> %{"access" => access["words"]}
      {:error, _not_theirs} -> %{}
    end
  end

  # A new artifact of a run that is one person's goes to nobody else by itself, so the
  # gate names no team it would be given to.
  defp publication_about(_new, %Session{private_to: to}, _owner) when is_binary(to),
    do: %{"teams" => []}

  defp publication_about(_new, session, _owner), do: %{"teams" => Artifacts.profile_teams(session.profile)}

  # Publishing as the session's owner; a new artifact of a run that is one person's is
  # private to them, and naming teams or the organisation for it is refused. A new version
  # of one already there goes to its readers, as any run's does.
  defp publish_artifact(%Session{private_to: to}, owner, %{"id" => id} = params, opts)
       when is_binary(to) and not is_nil(id),
       do: Artifacts.publish(owner, params, opts)

  defp publish_artifact(%Session{private_to: to}, owner, params, opts) when is_binary(to) do
    with {:person, %User{active: true} = person} <- {:person, Identity.get_user(to)},
         :ok <- kept_to_owner(params),
         params = Map.merge(params, %{"visibility" => "private", "teams" => []}),
         {:ok, published} <- Artifacts.publish(owner, Map.drop(params, ["owner"]), opts),
         :ok <- Artifacts.hand_to(published["id"], person, owner.subject) do
      {:ok, published}
    else
      {:person, _gone} ->
        {:error, Error.new(:forbidden, %{reason: "the person this run is for is not active"})}

      refused ->
        refused
    end
  end

  defp publish_artifact(_session, owner, params, opts), do: Artifacts.publish(owner, params, opts)

  defp kept_to_owner(params) do
    if params["teams"] in [nil, []] and params["visibility"] in [nil, "private"] and
         params["owner"] in [nil, "me"],
       do: :ok,
       else:
         {:error,
          Error.new(:forbidden, %{
            reason:
              "this run used a personal connection: what it publishes is its owner's, who shares it by hand"
          })}
  end

  defp at_epoch(_session, nil), do: :ok
  defp at_epoch(%Session{epoch: epoch}, epoch), do: :ok
  defp at_epoch(_session, _epoch), do: :stale_epoch

  # The level a pod's session proposes for: its own team's, or the organisation's.
  defp proposal_level("organisation", _session), do: {:ok, "organisation", nil}

  defp proposal_level("team", %Session{team_id: id}) when not is_nil(id) do
    case Identity.fetch_team(id) do
      nil -> {:error, Error.new(:not_found, %{reason: "the session's team is gone"})}
      team -> {:ok, "team", team}
    end
  end

  defp proposal_level("team", _session),
    do: {:error, Error.new(:invalid_params, %{reason: "this session runs in no team, so there is no team's memory to propose for"})}

  defp proposal_level(scope, _session),
    do: {:error, Error.new(:invalid_params, %{scope: scope, reason: "a proposal is for team or organisation"})}

  defp own_reason(:no_person), do: "the session's owner has no memory of their own"
  defp own_reason(reason) when is_binary(reason), do: reason
  defp own_reason(reason), do: inspect(reason)

  # The agent an entry came from, as the pod names it: kept beside the version as who wrote
  # the line.
  defp agent_of(%{"agent" => agent}) when is_binary(agent) and agent != "" and byte_size(agent) <= 128,
    do: [agent: agent]

  defp agent_of(_params), do: []

  defp fetch_bundle(%{"hash" => hash}, worker) when is_binary(hash) do
    Bundles.by_hash(hash, channel: channel_of(worker))
  end

  defp fetch_bundle(%{"channel" => channel, "version" => version}, _worker)
       when is_binary(channel) and (is_integer(version) or is_binary(version)) do
    Bundles.get(channel, version)
  end

  defp fetch_bundle(_params, _worker), do: nil

  defp channel_of(worker) do
    case Fleet.get_profile(worker.profile) do
      nil -> nil
      profile -> profile.config_bundle_channel
    end
  end

  # A pod that was not connected when its channel published never heard `config.updated`,
  # and one that restarted serves the version its volume's index names: until it is told,
  # its sessions are offered an older bundle's MCP servers and tool lists while their
  # `agent_started` names the version they were pinned to. So the hash a pod reports, at
  # enrolment and in every heartbeat, is compared with its channel's current version, and a
  # pod behind is sent the announcement it missed, the same push a publish sends. Once a
  # minute per version while it stays behind: a pod that cannot fetch the document, or
  # refuses it, says so in its own log, and is not asked again every five seconds.
  defp tell_current_bundle(%{worker: worker} = state) do
    case Bundles.owed(channel_of(worker), worker.bundle_hash) do
      nil ->
        state

      %Bundle{} = bundle ->
        if told_recently?(state.told_bundle, bundle.hash) do
          state
        else
          write(state, {:notification, "config.updated", Bundles.announcement(bundle)})
          %{state | told_bundle: {bundle.hash, System.monotonic_time(:millisecond)}}
        end
    end
  end

  defp told_recently?({hash, at}, hash),
    do: System.monotonic_time(:millisecond) - at < retell_bundle_ms()

  defp told_recently?(_told, _hash), do: false

  # Every rung, not only the team's. A release that gave back the team's slice and left
  # the person's held would make somebody's own cap drift upward with every session they
  # ever put to sleep, and nothing would say so until they could not start one.
  defp release_budget(session_id) do
    case Sessions.get(session_id) do
      %{} = session ->
        Budget.release(session.team_id, session_id, answerable_for(session), session.profile)

      _none ->
        :ok
    end
  end

  # Whose cap this session's spend counts against: the sponsor behind a trigger's run,
  # and otherwise the owner. The same answer the plane gave when it reserved, because a
  # release that named a different person would give back somebody else's slice.
  defp answerable_for(%{origin: %{"principal" => %{"subject" => subject}}})
       when is_binary(subject),
       do: subject

  defp answerable_for(%{owner_subject: subject}), do: subject

  # Turned into the ledger's shape here rather than trusted as sent: a worker names the
  # call and its cost, and the plane names whose session it was. Nothing a pod says about
  # ownership is read, which is the same rule enrolment follows.
  defp usage_records(session, records) when is_list(records) do
    Enum.reduce_while(records, {:ok, []}, fn record, {:ok, acc} ->
      case record do
        %{"gateway_request_id" => id} when is_binary(id) and id != "" ->
          {:cont,
           {:ok,
            [
              %{
                seq: non_negative(record["seq"]),
                session_id: session.id,
                owner_subject: session.owner_subject,
                model: record["model"] || "unknown",
                input_tokens: non_negative(record["input_tokens"]),
                output_tokens: non_negative(record["output_tokens"]),
                cost_micros: non_negative(record["cost_micros"]),
                priced: priced?(record),
                gateway_request_id: id,
                occurred_at: occurred_at(record["occurred_at"])
              }
              | acc
            ]}}

        _other ->
          {:halt, {:error, "every usage record needs a gateway_request_id"}}
      end
    end)
  end

  defp usage_records(_session, _records), do: {:error, "records is a list"}

  # Whether anybody said what a call cost. A pod says so in `priced`; one from before the
  # flag said it by sending a number as the cost, or none.
  defp priced?(%{"priced" => priced}) when is_boolean(priced), do: priced
  defp priced?(record), do: is_integer(record["cost_micros"])

  defp non_negative(n) when is_integer(n) and n >= 0, do: n
  defp non_negative(_other), do: 0

  # The event's own timestamp, so a record folded out of a log an hour later lands in
  # the window the call actually happened in — but never later than now. A pod whose
  # clock is ahead would otherwise write charges into a future no report asks about, and
  # a charge nobody can see is worse than one dated a few seconds early.
  defp occurred_at(ts) when is_binary(ts) do
    now = DateTime.utc_now()

    case DateTime.from_iso8601(ts) do
      {:ok, at, _offset} -> if DateTime.compare(at, now) == :gt, do: now, else: at
      _error -> now
    end
  end

  defp occurred_at(_other), do: DateTime.utc_now()

  # The highest sequence the pod claimed, for the case where there is nothing to charge.
  defp high_seq(%{"records" => records}) when is_list(records) do
    records |> Enum.map(&non_negative(&1["seq"])) |> Enum.max(fn -> 0 end)
  end

  defp high_seq(_params), do: 0

  defp record_usage(team_id, attrs, state) do
    case TeamBudget.record(team_id, attrs) do
      {:ok, _} -> {:ok, %{"recorded" => true}, state}
      {:error, reason} -> {:error, Error.new(:invalid_params, %{reason: inspect(reason)}), state}
    end
  end

  # -- enrolling --------------------------------------------------------------

  # A pod that has just enrolled is the authority on what it is holding. The plane's
  # record of that is a belief, and after a pod restarts the belief is a whole process
  # lifetime out of date: the pod comes back with nothing, while the plane still has every
  # session marked `active` on it.
  #
  # Left alone, those sessions are unreachable for good. Opening one takes the
  # already-running branch — it hands the client an endpoint and never tells the pod to
  # restore, because as far as the plane knows there is nothing to restore — and the
  # client's `subscribe` answers `not_found` for as long as anybody cares to retry. No
  # timeout expires and no retry helps.
  #
  # Dormant is exactly the right answer. The session's log is sealed in object storage and
  # the next open replays it onto a pod; what is lost is the process that was running it,
  # which was already lost when the pod went. A pod that merely reconnected still lists
  # everything it holds, so nothing of its is touched.
  #
  # Only ever on an answer. A pod that cannot be reached has said nothing about what it
  # holds, and reading silence as "holding none" would dormant a healthy fleet.
  #
  # Asked at enrolment and then again every minute for as long as this connection lasts,
  # not once: a pod that came back under its own name is healthy again, so the sweeper
  # never looks at what its row is believed to hold, and a question that failed at
  # enrolment left those sessions `active` for good. The question goes down this
  # connection, by its own pid, never by the pod's name: a task asking by name could
  # outlive the connection and reach whatever was registered under the name by then,
  # which in the suite was the next test's pod. A failed ask is not retried; the next one
  # is the retry, and it ends with the connection.
  #
  # An answer judges only what it could have named: a session placed on this pod before
  # it enrolled, or more than a minute before the question, longer than a pod is given to
  # take one. A session whose activation is on its way to the pod is not judged by an
  # answer that was put together before it arrived.
  defp reconcile_index(worker) do
    connection = self()
    Process.send_after(connection, :index, index_every_ms())
    placed_before = placed_before(worker, DateTime.utc_now())

    # In a task because the answer arrives on this socket, which this process is the one
    # reading: asking from inside the handler would deadlock waiting on its own reply.
    Task.start(fn ->
      case ask_index(connection) do
        {:ok, %{"sessions" => held}} when is_list(held) ->
          worker |> orphans(held, placed_before) |> Enum.each(&strand(worker, &1))

        {:ok, _other} ->
          :ok

        {:error, :connection_closed} ->
          :ok

        {:error, reason} ->
          Logger.warning(
            "troupe plane: #{worker.pod_name} did not say what it holds: #{inspect(reason)}"
          )
      end
    end)
  end

  defp ask_index(connection) do
    request(connection, "session.index", %{}, @index_timeout_ms)
  catch
    # The connection closed while the question was out: nobody to ask, and nothing said.
    :exit, {:timeout, _call} -> {:error, :timeout}
    :exit, _reason -> {:error, :connection_closed}
  end

  defp placed_before(worker, asked_at) do
    window = DateTime.add(asked_at, -index_grace_ms(), :millisecond)

    if worker.enrolled_at && DateTime.compare(worker.enrolled_at, window) == :gt,
      do: worker.enrolled_at,
      else: window
  end

  defp index_every_ms, do: Application.get_env(:troupe_plane, :index_every_ms, @index_every_ms)
  defp index_grace_ms, do: Application.get_env(:troupe_plane, :index_grace_ms, @index_grace_ms)

  defp retell_bundle_ms,
    do: Application.get_env(:troupe_plane, :retell_bundle_ms, @retell_bundle_ms)

  defp orphans(worker, held, placed_before) do
    on_pod = MapSet.new(held, &(is_map(&1) && &1["id"]))

    worker.id
    |> Sessions.on_worker(placed_before)
    |> Enum.reject(&MapSet.member?(on_pod, &1))
  end

  defp strand(worker, session_id) do
    with {:ok, _} <- Drain.strand(worker, session_id) do
      Logger.info(
        "troupe plane: #{session_id} is not on #{worker.pod_name} any more; it is dormant"
      )
    end
  end

  defp enrol(params, state) do
    with {:ok, token} <- fetch(params, "token"),
         {:ok, identity} <- state.verify.(token),
         {:ok, worker} <- Enrolment.enrol(identity, params) do
      {:ok, worker, identity}
    end
  end

  defp fetch(params, key) do
    case Map.get(params, key) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:error, {:missing, key}}
    end
  end

  # A pod name is one pod at a time, so a connection already registered under this one
  # belongs to a pod that is gone: killed and replaced under its own name faster than its
  # socket closed, which a StatefulSet does in seconds, and a kill sends no FIN, so the
  # socket stays open for the whole lease. Left registered, it made `for_pod` answer
  # nobody, the index question after enrolment went unanswered, and every session the
  # plane believed on the old pod stayed `active` for good — the sweeper never looks at a
  # row that is healthy again. Dropping it costs nothing: the fence in
  # `Fleet.disconnected/3` keeps its teardown off the row this enrolment just wrote.
  #
  # The value carries when this connection enrolled, which is how `for_pod` picks the
  # newest in the moment both are still here.
  defp register(worker) do
    registry = Connections.registry()
    key = {:pod, worker.namespace, worker.pod_name}

    for {pid, _value} <- Registry.lookup(registry, key), pid != self() do
      Logger.info(
        "troupe plane: #{worker.namespace}/#{worker.pod_name} enrolled again; " <>
          "dropping the connection its predecessor left open"
      )

      Process.exit(pid, :shutdown)
    end

    Registry.register(registry, key, {worker.id, System.monotonic_time()})
    Registry.register(registry, {:profile, worker.profile}, worker.id)
  end

  defp plaintext_refusal,
    do:
      "a registered machine enrols over TLS only, and this connection is plaintext: give " <>
        "the worker the CA its registration answered (TROUPE_PLANE_CA_PATH) so it dials " <>
        "with TLS, and rotate the machine's secret, which has crossed the network unencrypted"

  defp peer(state) do
    case :inet.peername(state.socket) do
      {:ok, {address, port}} -> "#{:inet.ntoa(address)}:#{port}"
      {:error, _} -> "an address it no longer has"
    end
  end

  defp error_for({:missing, key}), do: Error.new(:invalid_params, %{missing: key})
  defp error_for(:unauthenticated), do: Error.new(:unauthenticated)
  defp error_for(:wrong_audience), do: Error.new(:unauthenticated, %{reason: "wrong audience"})

  defp error_for({:wrong_service_account, name}),
    do: Error.new(:forbidden, %{reason: "service account #{name} may not enrol"})

  defp error_for({:not_a_worker_namespace, namespace}),
    do: Error.new(:forbidden, %{reason: "#{namespace} is not a worker namespace"})

  defp error_for(reason), do: Error.new(:invalid_params, %{reason: inspect(reason)})

  # A worker with no keys cannot verify a single session token, so a failure here is
  # logged loudly rather than swallowed: the pod will enrol, heartbeat, look healthy, and
  # refuse everybody.
  defp push_jwks(state) do
    case Tokens.jwks() do
      {:ok, jwks} ->
        write(state, {:notification, "jwks.updated", %{"jwks" => jwks}})
        state

      {:error, reason} ->
        Logger.error("troupe plane: could not read its own JWKS to push: #{inspect(reason)}")
        state
    end
  end

  defp write(state, message) do
    state.transport.send(state.socket, [JSONRPC.encode(message), ?\n])
  end

  defp setopts(%{transport: :ssl} = state, opts), do: :ssl.setopts(state.socket, opts)
  defp setopts(state, opts), do: :inet.setopts(state.socket, opts)

  # A count a heartbeat may carry: a whole number, none below zero, or nothing.
  defp figure(value) when is_integer(value) and value >= 0, do: value
  defp figure(_absent_or_odd), do: nil
end
