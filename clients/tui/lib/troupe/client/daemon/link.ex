defmodule Troupe.Client.Daemon.Link do
  @moduledoc """
  This process's connection to the local daemon — and the daemon itself, when none is
  running.

  On the first call it finds a daemon the way any client does (`Troupe.Protocol.Daemon`:
  `daemon.json`, a socket that answers) and, finding none, starts one *in this VM*: the
  same `Troupe.Gateway.Daemon` supervision tree the `troupe-daemon` binary runs, under
  `Troupe.Client.Daemons`, with the loopback WebSocket on. The TUI then talks to it over
  that socket like anything else would; embedding saves a process, not a protocol. The
  embedded daemon lives as long as this VM does and never idles out from under the UI.

  Fleet-level calls (`session.list`, `session.create`, `agents.list`, `identity.get`) go
  over one `Troupe.Protocol.Client` on the native transport; each attached session has its
  own `Troupe.Remote.Worker` on the WebSocket, so a session's stream never queues behind a
  listing. A listing that can take minutes, `worktree.list`, goes on a connection of its
  own (`call_apart/2`), so the fleet-level calls do not queue behind it either.

  ## The plane token

  The daemon registers and seals a private session with a plane token, which it cannot
  get: it signs nobody in. So when this machine is signed in to a plane (`troupe login`),
  every new connection to the daemon hands it the token with `identity.link`, and so does
  the token's renewal, a minute before it runs out (issue #365). A new connection is when,
  because it may be to a daemon with none: one this VM just embedded, or one that
  restarted. The daemon is linked as the person the plane names when it is linked to
  nobody yet or to them already; one linked to somebody else is left as it is.
  """

  use GenServer

  alias Troupe.Protocol.{Client, Endpoint, Words}
  alias Troupe.Remote.{Credentials, Discovery, RPC, Tokens}

  require Logger

  @name __MODULE__
  @call_timeout 30_000
  # How long a hand-over that failed for want of the plane waits to try again.
  @retry_ms 60_000

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: @name)

  @doc """
  Call a daemon method, starting or finding the daemon first.

  Answers, whatever happened to the connection or to this process: a terminal UI waits on
  these calls, and an exit here would be its own.
  """
  @spec call(String.t(), map()) :: {:ok, term()} | {:error, term()}
  def call(method, params), do: ask({:call, method, params}, @call_timeout + 5_000)

  @doc """
  `call/2`, with a daemon's refusal kept whole: `{:error, %{message, code, data}}`, `message`
  the sentence `call/2` answers, `code` the protocol's (`"forbidden"`) and `data` what the
  daemon put beside it, such as the consent an offer of a private session wants, in its own
  words. Anything else goes wrong as it does for `call/2`.
  """
  @spec call_with_data(String.t(), map()) :: {:ok, term()} | {:error, term()}
  def call_with_data(method, params), do: ask({:call, method, params, :data}, @call_timeout + 5_000)

  @doc """
  Call a daemon method on a connection of its own, made for the call and closed after it,
  from the calling process: for a read that can take a long while. The daemon answers one
  connection's calls in turn, so on the link such a call holds up every call behind it.
  `worktree.list` is one: in a repository of many worktrees it runs git several times for
  each, minutes of it on Windows, and a plain line's `agents.list` waited behind it until
  it gave up (#621). With no daemon answering yet this is `call/2`, which starts one.
  """
  @spec call_apart(String.t(), map()) :: {:ok, term()} | {:error, term()}
  def call_apart(method, params) do
    case Troupe.Protocol.Daemon.connect(spawn: false, client_info: client_info()) do
      {:ok, client} ->
        try do
          case request(client, method, params) do
            {:error, %{} = error} -> {:error, error_message(error)}
            {:error, :closed} -> {:error, unreachable(method)}
            answer -> answer
          end
        after
          Client.close(client)
        end

      {:error, :not_running} ->
        call(method, params)

      {:error, reason} ->
        {:error, "no connection to the daemon: #{inspect(reason)}"}
    end
  end

  @doc "The loopback WebSocket the daemon serves, for a per-session worker connection."
  @spec websocket() :: {:ok, %{port: :inet.port_number(), token: String.t()}} | {:error, term()}
  def websocket, do: ask(:websocket, @call_timeout)

  @doc "Make sure a daemon is answering; say where."
  @spec ensure() :: {:ok, Endpoint.t()} | {:error, term()}
  def ensure, do: ask(:ensure, @call_timeout)

  # This process gone (it is restarted, and the next call finds the daemon again) or past
  # its own deadline: words for the caller either way.
  defp ask(message, timeout) do
    GenServer.call(@name, message, timeout)
  catch
    :exit, {:timeout, _} -> {:error, "the daemon did not answer within #{Words.duration(timeout)}"}
    :exit, _gone -> {:error, "the daemon is not reachable"}
  end

  defp unreachable(method),
    do: "the daemon is not reachable: the connection closed during #{method}"

  defp forget_client(state) do
    if state.client, do: Troupe.Client.Events.daemon_link(false)
    %{state | client: nil, error: :closed}
  end

  @spec up?() :: boolean()
  def up? do
    GenServer.call(@name, :up?)
  catch
    :exit, _ -> false
  end

  @spec error() :: term() | nil
  def error do
    GenServer.call(@name, :error)
  catch
    :exit, _ -> :not_started
  end

  @doc """
  After the daemon was unlinked from here (`/unlink`): the token of the person this
  terminal is signed in as is handed over now, as at a new connection, so a second person
  on this login takes the daemon over from the terminal. Not when that person is
  `previous`, the one just unlinked, whose renewals stop handing it over too, until the
  next connection.
  """
  @spec take_over(String.t() | nil) :: :ok
  def take_over(previous) do
    with pid when is_pid(pid) <- Process.whereis(@name),
         do: send(pid, {:take_over, previous})

    :ok
  end

  @doc "Remember what `watch.set` answered for a session, for the status line."
  @spec put_watch(String.t(), boolean(), String.t() | nil) :: :ok
  def put_watch(sid, enabled?, backend), do: GenServer.cast(@name, {:watch, sid, enabled?, backend})

  @spec watch_status(String.t()) :: map()
  def watch_status(sid) do
    GenServer.call(@name, {:watch_status, sid})
  catch
    :exit, _ -> %{enabled: false, backend: nil}
  end

  ## Server

  @impl true
  def init(_opts) do
    {:ok, %{client: nil, endpoint: nil, embedded: nil, error: nil, watch: %{}, renew: nil}}
  end

  @impl true
  def handle_call(:up?, _from, state), do: {:reply, state.client != nil, state}
  def handle_call(:error, _from, state), do: {:reply, state.error, state}

  def handle_call({:watch_status, sid}, _from, state),
    do: {:reply, Map.get(state.watch, sid, %{enabled: false, backend: nil}), state}

  def handle_call(:ensure, _from, state) do
    case ensure_daemon(state) do
      {:ok, state} -> {:reply, {:ok, state.endpoint}, state}
      {:error, reason, state} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:websocket, _from, state) do
    case ensure_daemon(state) do
      {:ok, state} ->
        case Endpoint.discover_ws() do
          {:ok, ws} -> {:reply, {:ok, ws}, state}
          {:error, reason} -> {:reply, {:error, reason}, state}
        end

      {:error, reason, state} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:call, method, params}, from, state),
    do: handle_call({:call, method, params, :message}, from, state)

  def handle_call({:call, method, params, kept}, _from, state) do
    case ensure_client(state) do
      {:ok, state} ->
        case request(state.client, method, params) do
          {:ok, result} -> {:reply, {:ok, result}, state}
          {:error, %{} = error} -> {:reply, {:error, refusal(error, kept)}, state}
          {:error, :closed} -> {:reply, {:error, unreachable(method)}, forget_client(state)}
          {:error, reason} -> {:reply, {:error, reason}, state}
        end

      {:error, reason, state} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_cast({:watch, sid, enabled?, backend}, state) do
    {:noreply, %{state | watch: Map.put(state.watch, sid, %{enabled: enabled?, backend: backend})}}
  end

  # The protocol client reports its socket going away; the next call reconnects.
  @impl true
  def handle_info({:troupe_disconnected, reason}, state) do
    Logger.debug("daemon link: disconnected (#{inspect(reason)})")
    if state.client, do: Troupe.Client.Events.daemon_link(false)
    {:noreply, %{state | client: nil, error: reason}}
  end

  # A settings file the daemon writes changed, from this client or another (#57).
  def handle_info({:troupe_notification, "config.changed", params}, state) do
    Troupe.Client.Events.settings_changed(params)
    {:noreply, state}
  end

  # An agent was saved or deleted, by this client or another (root Decision 841).
  def handle_info({:troupe_notification, "agents.changed", params}, state) do
    Troupe.Client.Events.agents_changed(params)
    {:noreply, state}
  end

  # The token is due for renewal, or a hand-over failed for want of the plane. A daemon
  # this process is not connected to is handed one when it next is.
  def handle_info(:hand_over, %{client: client} = state) when is_pid(client),
    do: {:noreply, hand_over(%{state | renew: nil})}

  def handle_info(:hand_over, state), do: {:noreply, %{state | renew: nil}}

  def handle_info({:take_over, previous}, %{client: client} = state) when is_pid(client) do
    if state.renew, do: Process.cancel_timer(state.renew)
    link = self()
    Task.start(fn -> send(link, {:handed, handed_over(previous)}) end)
    {:noreply, %{state | renew: nil}}
  end

  def handle_info({:take_over, _previous}, state), do: {:noreply, state}

  def handle_info({:handed, result}, state) do
    {:noreply, renew_after(state, result)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # A daemon that has not answered in time has answered too: the caller gets an error it
  # can print, and this process, the one link to the daemon, lives on for the next call
  # rather than dying of the caller's (#231). So does one that closed the connection with
  # the call in it, which the protocol client answers `unavailable` as it ends, or
  # ended with before: the next call connects again, as it does after the daemon
  # restarts.
  defp request(client, method, params) do
    case Client.call(client, method, params, @call_timeout) do
      {:error, error} = answer -> if Client.closed?(error), do: {:error, :closed}, else: answer
      answer -> answer
    end
  catch
    :exit, {:timeout, _} ->
      {:error, "the daemon did not answer #{method} within #{Words.duration(@call_timeout)}"}

    :exit, _closed ->
      {:error, :closed}
  end

  ## Finding or starting the daemon

  defp ensure_daemon(%{endpoint: %Endpoint{} = endpoint} = state) do
    if Troupe.Protocol.Daemon.running?(endpoint: endpoint),
      do: {:ok, state},
      else: ensure_daemon(%{state | endpoint: nil, client: nil})
  end

  defp ensure_daemon(state) do
    case Troupe.Protocol.Daemon.ensure_running(spawn: false) do
      {:ok, endpoint} ->
        {:ok, %{state | endpoint: endpoint, error: nil}}

      {:error, :not_running} ->
        embed(state)
    end
  end

  # No daemon on this machine: run one here. Idle shutdown is off — the UI in front of
  # it is what keeps it up, and the UI going away takes the VM with it.
  defp embed(state) do
    spec =
      {Troupe.Gateway.Daemon, loopback: [enabled: true], idle_shutdown_ms: :timer.hours(24 * 365)}

    case DynamicSupervisor.start_child(Troupe.Client.Daemons, spec) do
      {:ok, pid} -> discovered(%{state | embedded: pid})
      {:error, {:already_started, pid}} -> discovered(%{state | embedded: pid})
      {:error, reason} -> {:error, {:daemon_failed, reason}, %{state | error: reason}}
    end
  end

  defp discovered(state) do
    case Endpoint.discover() do
      {:ok, endpoint} -> {:ok, %{state | endpoint: endpoint, error: nil}}
      {:error, reason} -> {:error, reason, %{state | error: reason}}
    end
  end

  defp ensure_client(%{client: client} = state) when is_pid(client) do
    if Process.alive?(client), do: {:ok, state}, else: ensure_client(%{state | client: nil})
  end

  defp ensure_client(state) do
    with {:ok, state} <- ensure_daemon(state) do
      {address, port} = Endpoint.connect_args(state.endpoint)

      case Client.connect(
             address: address,
             port: port,
             token: state.endpoint.token,
             owner: self(),
             client_info: client_info(),
             capabilities: %{"blobs" => true}
           ) do
        {:ok, client} ->
          Troupe.Client.Events.daemon_link(true)
          {:ok, hand_over(%{state | client: client, error: nil})}

        # A daemon whose socket answers and whose protocol does not, a wedged one above
        # all: which daemon, in words, is what a person can act on (#231).
        {:error, reason} ->
          message = "no connection to the daemon at #{Endpoint.describe(state.endpoint)}"
          {:error, "#{message}: #{inspect(reason)}", %{state | error: reason}}
      end
    end
  end

  ## The plane token (issue #365)

  # Out of this process: renewing the token is an HTTP round trip, and the link it ends in
  # is a call through this process. What it answers is when to do it again.
  defp hand_over(state) do
    link = self()
    Task.start(fn -> send(link, {:handed, handed_over()}) end)
    state
  end

  defp handed_over(previous \\ nil) do
    with {:ok, %{plane_url: plane}} <- signed_in(),
         {:ok, person} <- Tokens.person(plane),
         :ok <- not_previous(person, previous),
         {:ok, identity} <- call("identity.get", %{}),
         :ok <- ours(identity, person.subject, plane),
         {:ok, _linked} <- call("identity.link", link_params(person, identity, plane)) do
      take_back_if_signed_out(person, plane)
      {:ok, person.renew_at}
    end
  end

  # The sign-in was read before the daemon was asked anything, and a `troupe logout` may
  # have forgotten it and told the daemon to let go of the token in the meantime, before
  # this link gave it back. Whichever ends last decides: the sign-in is read again once the
  # daemon has the token, and a person no longer signed in at this plane has it taken off
  # the daemon again, by the call the logout makes.
  defp take_back_if_signed_out(person, plane) do
    case Credentials.fetch(plane) do
      {:ok, _still_signed_in} ->
        :ok

      :error ->
        params =
          %{command_id: RPC.command_id(), plane_url: plane, subject: person.subject}
          |> Map.reject(fn {_key, value} -> is_nil(value) end)

        call("identity.sign_out", params)
    end
  end

  defp signed_in do
    case Credentials.fetch() do
      {:ok, entry} -> {:ok, entry}
      :error -> {:error, :not_signed_in}
    end
  end

  # The person just unlinked from here is not linked again by it.
  defp not_previous(%{subject: subject}, subject) when is_binary(subject), do: {:error, :not_ours}
  defp not_previous(_person, _previous), do: :ok

  @doc """
  Whether `identity`, as the daemon answers `identity.get`, is this person's to link:
  unlinked, or linked to `subject` at `plane` already. A daemon somebody else linked, or
  linked at another plane, is theirs to change. `troupe login` asks the same question.
  """
  @spec ours(map(), String.t() | nil, String.t()) :: :ok | {:error, :no_subject | :not_ours}
  def ours(_identity, nil, _plane), do: {:error, :no_subject}
  def ours(%{"linked" => false}, _subject, _plane), do: :ok

  def ours(%{"subject" => subject, "plane_url" => url}, subject, plane) when is_binary(url) do
    if Discovery.base(url) == plane, do: :ok, else: {:error, :not_ours}
  end

  def ours(_identity, _subject, _plane), do: {:error, :not_ours}

  @doc "The `identity.link` params that hand `person`'s plane token over, keeping the name the daemon has."
  @spec link_params(Tokens.person(), map(), String.t()) :: map()
  def link_params(person, identity, plane) do
    %{
      command_id: RPC.command_id(),
      subject: person.subject,
      display_name: person.display_name || identity["display_name"],
      plane_url: plane,
      plane_token: person.token
    }
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  # Again a moment after the store would renew the token, so the daemon is handed the
  # renewed one before the one it holds runs out; and a while after a hand-over the plane
  # was not there for. Not when nobody is signed in or the daemon is somebody else's.
  defp renew_after(state, result) do
    if state.renew, do: Process.cancel_timer(state.renew)

    case result do
      {:ok, renew_at} when is_integer(renew_at) ->
        wait = max(renew_at - System.system_time(:millisecond) + 1_000, 1_000)
        %{state | renew: Process.send_after(self(), :hand_over, wait)}

      {:error, reason} when reason in [:not_signed_in, :logged_out, :no_subject, :not_ours] ->
        %{state | renew: nil}

      {:error, reason} ->
        Logger.debug("daemon link: the plane token was not handed over: #{inspect(reason)}")
        %{state | renew: Process.send_after(self(), :hand_over, @retry_ms)}

      _other ->
        %{state | renew: nil}
    end
  end

  defp version, do: to_string(Application.spec(:troupe, :vsn) || "dev")

  @doc """
  What this VM tells the daemon it is when it connects: `troupe`, the terminal UI, or
  `troupe-headless` once the runner has said this is a headless run (`:client_name`). The
  daemon names the sessions a connection creates to the provider by it (root Decision 787;
  Decision 147 here). With the platform, as the daemon's own `initialize` to a plane
  gives it.
  """
  @spec client_info() :: map()
  def client_info do
    info = %{
      "name" => Application.get_env(:troupe, :client_name, "troupe"),
      "version" => version(),
      "platform" => platform()
    }

    # Said only when on: a daemon then makes no plane call for the sessions this client
    # runs (`Troupe.CLI.LocalOnly`).
    if Troupe.CLI.LocalOnly.on?(), do: Map.put(info, "local_only", true), else: info
  end

  @doc """
  Where this client runs, in the daemon's words (`windows/x86_64`, `macos/aarch64`,
  `linux/x86_64`): the `client_info.platform` every `initialize` it makes gives, which a
  plane keeps beside the version it last served each person's client.
  """
  @spec platform() :: String.t()
  def platform do
    os =
      case :os.type() do
        {:win32, _} -> "windows"
        {:unix, :darwin} -> "macos"
        {_family, name} -> Atom.to_string(name)
      end

    arch =
      case :erlang.system_info(:system_architecture) |> List.to_string() |> String.split("-") do
        [arch | _] when arch in ["aarch64", "arm64"] -> "aarch64"
        [arch | _] when arch in ["x86_64", "amd64"] -> "x86_64"
        [arch | _] -> arch
      end

    os <> "/" <> arch
  end

  defp refusal(error, :message), do: error_message(error)

  defp refusal(error, :data) do
    %{
      message: error_message(error),
      code: Map.get(error, :message),
      data: if(is_map(Map.get(error, :data)), do: error.data, else: %{})
    }
  end

  defp error_message(%{message: message, data: %{"reason" => reason}}) when is_binary(reason),
    do: "#{message}: #{reason}"

  defp error_message(%{message: message}) when is_binary(message), do: message
  defp error_message(error), do: inspect(error)
end
