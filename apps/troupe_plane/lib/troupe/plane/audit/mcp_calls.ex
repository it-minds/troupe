defmodule Troupe.Plane.Audit.MCPCalls do
  @moduledoc """
  A pod session's MCP tool calls, as its gate decided them, written into the audit.

  "Could reach" is a claim; "did call, when, with what outcome" is evidence. A pod reports
  a turn's calls in one `session.mcp_calls`, and each becomes a `session.mcp_call` row on
  the session, in its owner's name (a trigger's run's its principal's, as its row names
  it), with `server`, `tool`, `verdict` (`allowed`, `asked` with `answer`, `refused`),
  `agent` and `at`, the call's own time as the pod said it. The row's `occurred_at` is
  when the plane wrote it: the chain is walked in that order, and a row dated back into
  it would break what the chain is for.

  Never the arguments, never the result, never a word of the session's: the pod does not
  send them and nothing here would take them. A sensitive session's calls are written the
  same way, since the tool's name is the rule's word and not the session's.

  A turn's report is bounded on the pod; where it left calls out, one
  `session.mcp_calls_dropped` row says how many, so the audit says where its evidence
  stops. A call the pod spelled wrongly is skipped, not guessed at. The rows of one report
  go in one transaction, so the chain's lock is taken once for the turn and a turn is
  recorded whole or not at all.
  """

  alias Troupe.Plane.Audit
  alias Troupe.Plane.Repo
  alias Troupe.Plane.Sessions.Session
  alias Troupe.Protocol.Text

  @verdicts ~w(allowed asked refused)
  @answers ~w(allow deny unattended)
  # A server's or a tool's name, or an agent's, as far as a row keeps it.
  @max_name 256

  @doc "Write the report's calls as audit rows on `session`; answers how many it wrote."
  @spec record(Session.t(), map()) :: %{String.t() => non_neg_integer()}
  def record(%Session{} = session, params) do
    details = params["calls"] |> List.wrap() |> Enum.flat_map(&detail/1)
    dropped = dropped(params["truncated"])

    {:ok, :ok} =
      Repo.transaction(fn ->
        for detail <- details do
          {:ok, _row} = row(session, "session.mcp_call", detail)
        end

        if dropped > 0 do
          {:ok, _row} = row(session, "session.mcp_calls_dropped", %{"count" => dropped})
        end

        :ok
      end)

    %{"recorded" => length(details), "dropped" => dropped}
  end

  # The owner acts and on their own authority, as `admin.mcp.call` is the administrator's.
  defp row(%Session{owner_subject: owner, id: id}, action, detail),
    do: Audit.record(owner, action, id, detail, on_behalf_of: owner)

  defp detail(%{"server" => server, "tool" => tool, "verdict" => verdict} = call)
       when is_binary(server) and server != "" and is_binary(tool) and tool != "" and
              verdict in @verdicts do
    %{
      "server" => Text.cut(server, @max_name),
      "tool" => Text.cut(tool, @max_name),
      "verdict" => verdict,
      "answer" => answer(verdict, call["answer"]),
      "agent" => agent(call["agent"]),
      "at" => at(call["at"])
    }
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
    |> List.wrap()
  end

  defp detail(_malformed), do: []

  defp answer("asked", answer) when answer in @answers, do: answer
  defp answer(_verdict, _answer), do: nil

  defp agent(agent) when is_binary(agent) and agent != "", do: Text.cut(agent, @max_name)
  defp agent(_none), do: "root"

  # The call's time as the pod said it, kept only where it reads as one.
  defp at(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, time, _offset} -> DateTime.to_iso8601(time)
      _not_a_time -> nil
    end
  end

  defp at(_none), do: nil

  defp dropped(count) when is_integer(count) and count > 0, do: count
  defp dropped(_none), do: 0
end
