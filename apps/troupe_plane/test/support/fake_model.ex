defmodule Troupe.Plane.FakeModel do
  @moduledoc """
  A model's provider for a test of the plane's own model: a Bandit server speaking Chat
  Completions, on one of this machine's own addresses the plane's address check allows
  (loopback is refused, as it should be), reached by the name `model.example.test`.

  It answers from a queue the test gives, one reply per request and the last repeated, and
  tells the test process of every request: `{:model_request, path, headers, body}`, the
  headers a map and the body decoded.
  """

  @behaviour Plug

  import ExUnit.Callbacks, only: [start_supervised!: 1, on_exit: 1]

  alias Troupe.Plane.Triggers.Notify

  @host "model.example.test"

  @doc """
  Start one, answering `replies` in order: each `{status, headers, body}`, a map body sent
  as JSON. Answers the base URL it is reached at.
  """
  @spec start!([{pos_integer(), [{String.t(), String.t()}], term()}]) :: String.t()
  def start!(replies) do
    address = own_address()
    {:ok, queue} = Agent.start_link(fn -> replies end)

    listener =
      start_supervised!(
        Supervisor.child_spec(
          {Bandit,
           plug: {__MODULE__, {self(), queue}},
           scheme: :http,
           ip: address,
           port: 0,
           startup_log: false},
          id: make_ref()
        )
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(listener)

    Application.put_env(:troupe_plane, :notify_resolver, fn
      @host -> [address]
      _other -> []
    end)

    on_exit(fn -> Application.delete_env(:troupe_plane, :notify_resolver) end)
    "http://#{@host}:#{port}"
  end

  @doc "A Chat Completions answer whose message is `answer` as JSON, with `usage`."
  @spec answer(term(), map()) :: map()
  def answer(answer, usage \\ %{"prompt_tokens" => 120, "completion_tokens" => 40}) do
    content = if is_binary(answer), do: answer, else: Jason.encode!(answer)

    %{
      "id" => "chatcmpl-fake",
      "model" => "fake-model-1",
      "choices" => [%{"index" => 0, "message" => %{"role" => "assistant", "content" => content}}],
      "usage" => usage
    }
  end

  @impl Plug
  def init(state), do: state

  @impl Plug
  def call(conn, {test, queue}) do
    {:ok, body, conn} = Plug.Conn.read_body(conn)

    send(
      test,
      {:model_request, conn.request_path, Map.new(conn.req_headers), Jason.decode!(body)}
    )

    {status, headers, reply} =
      Agent.get_and_update(queue, fn
        [last] -> {last, [last]}
        [next | rest] -> {next, rest}
      end)

    conn =
      Enum.reduce(headers, conn, fn {name, value}, conn ->
        Plug.Conn.put_resp_header(conn, name, value)
      end)

    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, Jason.encode!(reply))
  end

  # One of this machine's own IPv4 addresses that the plane's address check allows, as a
  # model on the cluster's network would have.
  defp own_address do
    {:ok, interfaces} = :inet.getifaddrs()

    allowed =
      for {_name, options} <- interfaces,
          {:addr, {_a, _b, _c, _d} = address} <- options,
          Notify.allowed?("http://#{:inet.ntoa(address)}/") == :ok,
          do: address

    case allowed do
      [address | _rest] -> address
      [] -> raise "needs an interface with an IPv4 address the check allows, not loopback"
    end
  end
end
