defmodule Troupe.MCP.Stdio do
  @moduledoc """
  One local MCP server on its standard streams (Decision 654).

  The server is a subprocess speaking newline-delimited JSON-RPC: `initialize`, then
  `tools/list`, then `tools/call` for as long as the session lives. It runs under the
  reaper in its stdio mode, so the owner's bytes reach it and the owner dying takes it
  down; on Windows, where the reaper has no such mode, it runs as a plain port and
  exits on its own when its stdin closes, which is what the MCP contract asks of it.

  The tools it advertises become `Troupe.MCP.Tool` values named `mcp.<server>.<tool>`,
  which is how every other MCP tool is spelled here, and go through the same allowlist,
  permission map and approval gate as a built-in.
  """

  use GenServer

  alias Troupe.{Config, Executable, MCP, Reaper, Views}
  alias Troupe.MCP.Tool
  alias Troupe.Tools.Output

  require Logger

  @protocol_version "2025-06-18"
  @call_timeout 60_000

  defstruct [
    :session_id,
    :name,
    :config,
    :port,
    state: :connecting,
    error: nil,
    buffer: "",
    next_id: 1,
    pending: %{},
    tools: []
  ]

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    session_id = Keyword.fetch!(opts, :session_id)
    name = Keyword.fetch!(opts, :name)
    GenServer.start_link(__MODULE__, opts, name: Troupe.Registry.mcp_server(session_id, name))
  end

  @doc "The tools the server advertised, as `Troupe.MCP.Tool` values; `[]` until ready."
  @spec tools(String.t(), String.t()) :: [Tool.t()]
  def tools(session_id, name), do: call(session_id, name, :tools, [])

  @doc "What a client shows: `%{name, state, tools, error}`."
  @spec status(String.t(), String.t()) :: map()
  def status(session_id, name),
    do:
      call(session_id, name, :status, %{
        name: name,
        state: :stopped,
        tools: [],
        error: "not running"
      })

  @doc "Call one of the server's tools; the text of its content blocks, or the error."
  @spec call_tool(String.t(), String.t(), String.t(), map()) ::
          {:ok, String.t()} | {:error, String.t()}
  def call_tool(session_id, name, tool, args) do
    GenServer.call(
      Troupe.Registry.mcp_server(session_id, name),
      {:call_tool, tool, args},
      @call_timeout
    )
  catch
    :exit, {:timeout, _} -> {:error, "the MCP server #{name} did not answer in time"}
    :exit, _ -> {:error, "the MCP server #{name} is not running"}
  end

  @doc "Read one of the server's resources: its `contents`, or why not in a sentence."
  @spec read_resource(String.t(), String.t(), String.t()) :: {:ok, [map()]} | {:error, String.t()}
  def read_resource(session_id, name, uri) do
    GenServer.call(Troupe.Registry.mcp_server(session_id, name), {:read_resource, uri}, @call_timeout)
  catch
    :exit, {:timeout, _} -> {:error, "the MCP server #{name} did not answer in time"}
    :exit, _ -> {:error, "the MCP server #{name} is not running"}
  end

  @doc """
  Run a server once, outside any session, until it is ready or has failed; then stop
  it and say what it offered. What `mcp.check` does before a server is kept: the
  server is started under a session id of its own, waited for, and told to exit by
  its stdin closing, as a session's end tells it.
  """
  @spec probe(String.t(), map(), Path.t() | nil, pos_integer()) :: map()
  def probe(name, config, cwd, timeout \\ 20_000) do
    session_id = "probe-" <> Integer.to_string(System.unique_integer([:positive]))

    task =
      Task.async(fn ->
        case start_link(session_id: session_id, name: name, config: config, cwd: cwd) do
          {:ok, pid} ->
            status = await(session_id, name, timeout)
            GenServer.stop(pid, :normal)
            status

          {:error, reason} ->
            %{name: name, state: :error, tools: [], error: "could not start: #{inspect(reason)}"}
        end
      end)

    Task.await(task, timeout + 5_000)
  end

  defp await(session_id, name, waited) do
    case status(session_id, name) do
      %{state: :connecting} when waited > 0 ->
        Process.sleep(200)
        await(session_id, name, waited - 200)

      %{state: :connecting} = status ->
        %{status | state: :error, error: "did not answer initialize in time"}

      status ->
        status
    end
  end

  defp call(session_id, name, message, default) do
    GenServer.call(Troupe.Registry.mcp_server(session_id, name), message)
  catch
    :exit, _ -> default
  end

  ## Server

  @impl GenServer
  def init(opts) do
    session_id = Keyword.fetch!(opts, :session_id)
    name = Keyword.fetch!(opts, :name)
    config = Keyword.fetch!(opts, :config)
    Process.set_label("troupe mcp #{name} #{session_id}")
    # A port that fails ends with an exit signal of its own: on Windows a write to a server
    # that has exited, or closed its input, ends it with `epipe`. That is the
    # server's status, read in `handle_info/2`, not a reason for this process to go too.
    Process.flag(:trap_exit, true)

    state = %__MODULE__{session_id: session_id, name: name, config: config}

    case open(config, Keyword.get(opts, :cwd)) do
      {:ok, port} ->
        {:ok, %{state | port: port}, {:continue, :initialize}}

      {:error, reason} ->
        Logger.warning("troupe: MCP server #{name} could not start: #{Reaper.explain(reason)}")
        {:ok, %{state | state: :error, error: "could not start: #{Reaper.explain(reason)}"}}
    end
  end

  @impl GenServer
  def handle_continue(:initialize, state) do
    {:noreply,
     request(state, "initialize", %{
       "protocolVersion" => @protocol_version,
       "capabilities" => %{},
       "clientInfo" => %{"name" => "troupe", "version" => version()}
     })}
  end

  @impl GenServer
  def handle_call(:tools, _from, state), do: {:reply, state.tools, state}

  def handle_call(:status, _from, state) do
    {:reply,
     %{
       name: state.name,
       state: state.state,
       tools: Enum.map(state.tools, & &1.remote_name),
       about: Enum.map(state.tools, &Tool.about/1),
       error: state.error
     }, state}
  end

  def handle_call({:call_tool, tool, args}, from, %{state: :ready} = state) do
    id = state.next_id
    state = request(state, "tools/call", %{"name" => tool, "arguments" => args})
    {:noreply, %{state | pending: Map.put(state.pending, id, from)}}
  end

  def handle_call({:read_resource, uri}, from, %{state: :ready} = state) do
    id = state.next_id
    state = request(state, "resources/read", %{"uri" => uri})
    {:noreply, %{state | pending: Map.put(state.pending, id, {:resource, from})}}
  end

  def handle_call({:read_resource, _uri}, _from, state) do
    {:reply, {:error, "the MCP server #{state.name} is #{state.state}: #{state.error || "still connecting"}"}, state}
  end

  def handle_call({:call_tool, _tool, _args}, _from, state) do
    {:reply,
     {:error,
      "the MCP server #{state.name} is #{state.state}: #{state.error || "still connecting"}"},
     state}
  end

  @impl GenServer
  def handle_info({port, {:data, {:eol, chunk}}}, %{port: port} = state) do
    {:noreply, handle_line(state.buffer <> chunk, %{state | buffer: ""})}
  end

  def handle_info({port, {:data, {:noeol, chunk}}}, %{port: port} = state) do
    {:noreply, %{state | buffer: state.buffer <> chunk}}
  end

  def handle_info({port, {:exit_status, code}}, %{port: port} = state),
    do: {:noreply, stopped(state, "exited with status #{code}")}

  # A port that ended without an exit status. On Windows, where the server is a plain port,
  # a write to one that has exited or closed its input ends the port with `epipe` and
  # nothing follows it, so that is all there is to say.
  def handle_info({:EXIT, port, reason}, %{port: port} = state),
    do: {:noreply, stopped(state, ended(reason))}

  def handle_info(_message, state), do: {:noreply, state}

  # A crash report prints the state, and the server's environment can hold a credential
  # (Decision 857): it prints the names, as `Troupe.Session.MCP` does. The report's
  # stacktrace prints the state too, as an argument of the call that failed, which no
  # `format_status/1` reaches: the `Inspect` below the module does.
  @impl GenServer
  def format_status(status), do: Map.replace_lazy(status, :state, &redacted/1)

  @doc false
  @spec redacted(%__MODULE__{}) :: %__MODULE__{}
  def redacted(%__MODULE__{config: config} = state),
    do: %{state | config: Config.redacted_server(config)}

  # Only callers are answered; the lifecycle requests (`:initialize`, `:tools_list`) have
  # nobody waiting.
  defp stopped(state, error) do
    for {_id, from} <- state.pending,
        is_tuple(from),
        do: GenServer.reply(from, {:error, "the MCP server #{state.name} exited"})

    %{state | state: :stopped, error: error, pending: %{}, port: nil}
  end

  defp ended(:epipe), do: "closed its input"
  defp ended(reason), do: "ended (#{inspect(reason)})"

  ## Protocol

  defp handle_line(line, state) do
    case Jason.decode(line) do
      {:ok, %{"id" => id} = message} -> handle_reply(message, id, state)
      # Notifications and requests from the server: nothing this side acts on.
      {:ok, _} -> state
      {:error, _} -> state
    end
  end

  defp handle_reply(message, id, state) do
    case Map.pop(state.pending, id) do
      {nil, _} -> state
      {:initialize, pending} -> after_initialize(message, %{state | pending: pending})
      {:tools_list, pending} -> after_tools_list(message, %{state | pending: pending})
      {{:resource, from}, pending} -> reply_resource(from, message, %{state | pending: pending})
      {from, pending} -> reply_tool(from, message, %{state | pending: pending})
    end
  end

  defp after_initialize(%{"result" => _}, state) do
    state
    |> notify("notifications/initialized", %{})
    |> request("tools/list", %{})
  end

  defp after_initialize(%{"error" => error}, state),
    do: fail(state, "initialize refused: #{describe(error)}")

  defp after_initialize(_other, state),
    do: fail(state, "answered initialize with neither a result nor an error")

  defp after_tools_list(%{"result" => %{"tools" => listed}}, state) when is_list(listed) do
    tools = Enum.map(listed, &tool(state, &1))
    Logger.debug("troupe: MCP server #{state.name} offers #{length(tools)} tools")
    %{state | tools: tools, state: :ready, error: nil}
  end

  defp after_tools_list(%{"error" => error}, state),
    do: fail(state, "tools/list refused: #{describe(error)}")

  defp after_tools_list(_other, state), do: fail(state, "tools/list answered without tools")

  defp reply_resource(from, %{"result" => %{"contents" => contents}}, state) when is_list(contents) do
    GenServer.reply(from, {:ok, contents})
    state
  end

  defp reply_resource(from, %{"error" => error}, state) do
    GenServer.reply(from, {:error, "the MCP server refused: #{describe(error)}"})
    state
  end

  defp reply_resource(from, _other, state) do
    GenServer.reply(from, {:error, "the MCP server answered resources/read without contents"})
    state
  end

  defp reply_tool(from, %{"result" => %{"isError" => true} = result}, state) do
    GenServer.reply(from, {:error, Tool.render(result)})
    state
  end

  defp reply_tool(from, %{"result" => result}, state) do
    GenServer.reply(from, {:ok, Tool.render(result)})
    state
  end

  defp reply_tool(from, %{"error" => error}, state) do
    GenServer.reply(from, {:error, "the MCP server refused: #{describe(error)}"})
    state
  end

  defp tool(state, listed) do
    session_id = state.session_id
    name = state.name
    remote = listed["name"]
    view = Views.uri_of(listed)
    about_view = view && %{server: name, tool: remote, uri: view}

    %Tool{
      name: MCP.tool_name(name, remote),
      remote_name: remote,
      server: name,
      description:
        String.trim(listed["description"] || "A tool of the #{name} MCP server.") <>
          "\n\nProvided by the #{name} MCP server.",
      schema: listed["inputSchema"] || %{"type" => "object", "properties" => %{}},
      default_permission: Map.get(state.config, :permission, :ask),
      files: stores_files?(state.config, remote),
      outside: outside_text?(state.config, remote),
      view: view,
      run: fn args, ctx ->
        session_id
        |> call_tool(name, remote, args)
        |> Output.cap_result(ctx)
        |> Views.attach(&read_resource(session_id, name, &1), about_view, ctx)
      end
    }
    |> Map.merge(Tool.said(listed))
  end

  # Where the organisation keeps files, as the server's entry declares it (`stores: files`,
  # and `files` naming the tools, or none for all of them).
  defp stores_files?(%{stores: :files} = config, remote),
    do: Map.get(config, :files, :all) == :all or remote in config.files

  defp stores_files?(_config, _remote), do: false

  # A tool that returns outside text, as the server's entry declares it
  # (`returns: outside_text`, and `outside_text` naming the tools, or none for all of them).
  defp outside_text?(%{returns: :outside_text} = config, remote),
    do: Map.get(config, :outside_text, :all) == :all or remote in config.outside_text

  defp outside_text?(_config, _remote), do: false

  defp describe(%{"message" => message}), do: message
  defp describe(error), do: inspect(error)

  defp fail(state, error) do
    Logger.warning("troupe: MCP server #{state.name}: #{error}")
    %{state | state: :error, error: error}
  end

  defp request(%{port: nil} = state, _method, _params), do: state

  defp request(state, method, params) do
    id = state.next_id
    message = %{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}

    if sent?(state.port, message) do
      pending =
        case method do
          "initialize" -> Map.put(state.pending, id, :initialize)
          "tools/list" -> Map.put(state.pending, id, :tools_list)
          _ -> state.pending
        end

      %{state | next_id: id + 1, pending: pending}
    else
      closed(state)
    end
  end

  defp notify(%{port: nil} = state, _method, _params), do: state

  defp notify(state, method, params) do
    if sent?(state.port, %{"jsonrpc" => "2.0", "method" => method, "params" => params}),
      do: state,
      else: closed(state)
  end

  # A port already closed is `badarg`: the server has exited, and its exit status,
  # which comes before the port closes, is already on its way here and says more.
  defp sent?(port, message) do
    Port.command(port, [Jason.encode!(message), "\n"])
  rescue
    ArgumentError -> false
  end

  defp closed(state), do: %{state | state: :stopped, error: "closed its input"}

  ## Process

  # The command as written (Decision 846): a name is found on the PATH alone, never in the
  # daemon's current directory; a relative path is from the server's `cd`, else the
  # workspace, and with neither it is refused rather than read from the current directory.
  defp open(config, cwd) do
    config = Map.new(config, fn {key, value} -> {to_string(key), value} end)
    env = Enum.map(config["env"] || %{}, fn {k, v} -> {to_string(k), to_string(v)} end)
    base = config["cd"] || cwd

    with {:ok, exe} <- Executable.resolve(config["command"], base) do
      Reaper.open_stdio(base || File.cwd!(), [exe | List.wrap(config["args"])], env: env)
    end
  end

  defp version, do: to_string(Application.spec(:troupe_core, :vsn) || "dev")
end

defimpl Inspect, for: Troupe.MCP.Stdio do
  def inspect(state, opts), do: Inspect.Any.inspect(Troupe.MCP.Stdio.redacted(state), opts)
end
