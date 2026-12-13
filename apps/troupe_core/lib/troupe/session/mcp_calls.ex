defmodule Troupe.Session.MCPCalls do
  @moduledoc """
  What the gate decided about a session's MCP tool calls, handed on as evidence.

  "Could reach" is a claim; "did call, when, with what outcome" is evidence. Every MCP
  tool call a session makes passes the gate in `Troupe.Tools` once, whatever the server's
  transport, and the verdict is final there: allowed, asked with the answer that came, or
  refused. This module hands that verdict to the sink the host configured
  (`:mcp_calls_sink`): on a pod `Troupe.Worker.MCPCalls`, which reports a turn's calls to
  the plane in one message for its audit; on a person's own machine there is no sink, and
  nothing is kept beyond the session's log, which is theirs.

  Metadata only: the server, the tool, the verdict and its answer, the agent that called
  and when. Never the arguments, never the result, never a word of the session's: an
  argument can hold what the session read, and the audit is read by people the session's
  words are not for. A sensitive session's calls are recorded the same way, since the
  tool's name is the rule's word and not the session's.

  A built-in tool and a person's client's tool are no MCP call and leave nothing here. Nor
  does a call to a tool the session was never offered (an unknown name, a server its team
  is not entitled to): it was answered as a tool that is not there, and there is no
  verdict on it to record.
  """

  alias Troupe.Tool.Ctx

  defmodule Sink do
    @moduledoc """
    Where a call's verdict goes once the gate has given it.

    A behaviour rather than a call, as `Troupe.Session.Usage.Sink` is, because a session
    runs in places that want different answers: a pod collects verdicts for the plane's
    audit, a laptop has no plane and keeps none, a test looks at them. `record/2` is called
    from the process the gate runs in, a tool's task or the agent itself, and must not
    block it.
    """

    @callback record(session_id :: String.t(), call :: Troupe.Session.MCPCalls.t()) :: :ok
  end

  @typedoc "The gate's word on the call: it ran, a person was asked, or it was refused."
  @type verdict :: :allowed | :asked | :refused

  @typedoc """
  One call as recorded: `answer` is the word the gate heard for a call it asked about,
  `allow` or `deny`, or `unattended` where nobody was there to answer and the session's
  mode answered no; `nil` for a call nobody was asked about.
  """
  @type t :: %{
          server: String.t(),
          tool: String.t(),
          verdict: String.t(),
          answer: String.t() | nil,
          agent: String.t(),
          at: DateTime.t()
        }

  @doc """
  Record the gate's verdict on a call to `tool` in `ctx`, where the tool is a server's
  and a sink is configured; otherwise nothing. `answer` is what `Troupe.Session.Approvals`
  answered an asked call with, in the terms the gate hears it.
  """
  @spec record(Troupe.Tool.handle(), Ctx.t(), verdict(), term()) :: :ok
  def record(tool, ctx, verdict, answer \\ nil)

  def record(%Troupe.MCP.Tool{server: server, remote_name: name}, %Ctx{} = ctx, verdict, answer)
      when verdict in [:allowed, :asked, :refused] do
    case Application.get_env(:troupe_core, :mcp_calls_sink) do
      nil ->
        :ok

      sink ->
        sink.record(ctx.session_id, %{
          server: server,
          tool: name,
          verdict: Atom.to_string(verdict),
          answer: if(verdict == :asked, do: word(answer)),
          agent: List.last(ctx.agent_path) || "root",
          at: DateTime.utc_now()
        })
    end
  end

  def record(_not_a_servers, _ctx, _verdict, _answer), do: :ok

  @doc "A call as the wire carries it, its time in ISO 8601."
  @spec to_json(t()) :: map()
  def to_json(%{at: %DateTime{} = at} = call) do
    call
    |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)
    |> Map.put("at", DateTime.to_iso8601(at))
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  # A standing allow for the session answers `allow` as a person's yes does: it is the
  # answer the gate heard, and whose it was is the approval's record, not this one.
  defp word(:allow), do: "allow"
  defp word({:allow, _given}), do: "allow"
  defp word({:deny, :unattended}), do: "unattended"
  defp word(_no), do: "deny"
end
