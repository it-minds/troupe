defmodule Troupe.Plane.Admin.MCPCall do
  @moduledoc """
  An administrator's test call of one of a profile's MCP tools, as the profile, step by
  step (#1378), behind `admin.mcp.call`, which `Troupe.Plane.Admin` delegates here.

  **Where it runs.** On a pod of the profile, never here: the plane pushes `mcp.probe` to
  one (`Troupe.Worker.MCPProbe`), which calls the server exactly as a session's tool call
  does, with the pod's network, egress and identity. A call from the plane's own pod would
  test another network path and another identity, and could pass where every session
  fails. A profile with no pod up is said so, with what to do; nothing is started for it.

  **What it answers.** The steps (credential, connection, discovery, call), each with when
  it started, how long it took, `ok`, `failed` or `skipped`, and what it found; the tool's
  raw result; `stopped_at`, the step a failure stopped at. The connection step carries the
  cluster policy's word on the server's host, as `admin.mcp.check` gives it. A `person`
  server is explained rather than called: the plane holds nobody's credential.

  **Guard rails.** A platform admin's alone: a profile's servers answer as the profile,
  whose data is every team's that uses it, and a team admin administers a team, not a
  profile. A tool the server does not mark read-only is called only with `confirm` equal to
  its name; without it the probe stops before the call and answers `confirm`, the name to
  type. Every attempt is audited as `mcp.call` under the profile, with the server, the tool
  and the outcome, never the arguments or the answer. The answer is shown to whoever asked
  and kept nowhere.
  """

  alias Troupe.Plane.{Audit, ClusterPolicy, Fleet}
  alias Troupe.Plane.Control.Router
  alias Troupe.Plane.Fleet.Extends
  alias Troupe.Protocol.Error

  # Long enough for a token from the identity provider (the pod waits up to a minute for
  # one) and the server's three answers.
  @push_ms 150_000

  @doc "Call `tool` on the profile's `server` from a pod of the profile, and say each step."
  @spec call(map(), String.t(), String.t(), String.t() | nil, map() | nil, String.t() | nil) ::
          {:ok, map()} | {:error, Error.t()}
  def call(actor, profile, server, tool, arguments, confirm) do
    with {:ok, entry} <- server_of(profile, server),
         :ok <- arguments_shape(arguments) do
      mode = entry["credentialMode"] || "profile"
      base = %{profile: profile, server: server, tool: tool, mode: mode, url: entry["url"]}

      answer =
        if mode == "person",
          do: person(base),
          else:
            probe(base, egress(entry["url"]), arguments || %{}, confirm == tool and tool != nil)

      record(actor, base, answer)
      {:ok, answer}
    end
  end

  # The servers the profile's pods load: its bundle in effect, its own servers with it.
  defp server_of(profile, name) do
    case Fleet.get_profile(profile) do
      nil ->
        {:error, Error.new(:not_found, %{profile: profile})}

      _row ->
        servers =
          case Extends.resolve(profile) do
            {:ok, resolved} -> List.wrap(resolved.attrs["spec"]["mcpServers"])
            {:error, _reason} -> []
          end

        case Enum.find(servers, &(&1["name"] == name)) do
          nil ->
            {:error,
             Error.new(:not_found, %{
               profile: profile,
               server: name,
               servers: Enum.map(servers, & &1["name"]),
               reason: "#{profile}'s pods load no MCP server named #{name}"
             })}

          entry ->
            {:ok, entry}
        end
    end
  end

  defp arguments_shape(nil), do: :ok
  defp arguments_shape(arguments) when is_map(arguments), do: :ok

  defp arguments_shape(_other),
    do:
      {:error,
       Error.new(:invalid_params, %{field: "arguments", reason: "arguments is a JSON object"})}

  defp person(base) do
    Map.merge(base, %{
      outcome: "person",
      pod: nil,
      stopped_at: "credential",
      steps: [
        %{
          "name" => "credential",
          "started_at" => DateTime.to_iso8601(DateTime.utc_now()),
          "duration_ms" => 0,
          "outcome" => "skipped",
          "detail" => %{
            "mode" => "person",
            "reason" =>
              "#{base.server} is called with the credential of the person who runs the " <>
                "session, and the plane holds nobody's, so it cannot be called from here: " <>
                "a session's owner connects it and calls it as themselves"
          }
        }
      ]
    })
  end

  defp egress(url) do
    case URI.parse(to_string(url)) do
      %URI{host: host} when is_binary(host) and host != "" ->
        %{"host" => host, "allowed" => ClusterPolicy.egress_allowed?(host)}

      _none ->
        nil
    end
  end

  # A healthy pod of the profile with a fresh heartbeat, the least busy first; one the plane
  # cannot reach is passed over for the next.
  defp probe(base, egress, arguments, write) do
    params = %{
      "server" => base.server,
      "tool" => base.tool,
      "arguments" => arguments,
      "write" => write
    }

    case pods(base.profile) do
      [] -> no_pod(base)
      pods -> push(pods, base, egress, params)
    end
  end

  defp pods(profile) do
    cutoff = DateTime.add(DateTime.utc_now(), -Fleet.lease_timeout_ms(), :millisecond)

    profile
    |> Fleet.list_workers()
    |> Enum.filter(
      &(&1.healthy and &1.last_heartbeat_at != nil and
          DateTime.compare(&1.last_heartbeat_at, cutoff) == :gt)
    )
    |> Enum.sort_by(&{&1.draining, &1.active_sessions, &1.ordinal})
  end

  defp push([], base, _egress, _params), do: no_pod(base)

  defp push([pod | rest], base, egress, params) do
    case Router.push(pod, "mcp.probe", params, @push_ms) do
      {:error, :not_connected} ->
        push(rest, base, egress, params)

      {:ok, answer} ->
        steps = Enum.map(answer["steps"] || [], &with_egress(&1, egress))

        Map.merge(base, %{
          outcome: outcome(answer),
          pod: pod.pod_name,
          steps: steps,
          stopped_at: answer["stopped_at"],
          result: answer["result"],
          confirm: answer["confirm"]
        })

      {:error, reason} ->
        Map.merge(base, %{
          outcome: "not_called",
          pod: pod.pod_name,
          steps: [],
          stopped_at: nil,
          reason: "#{pod.pod_name} did not answer the test call: #{refusal(reason)}"
        })
    end
  end

  defp with_egress(%{"name" => "connection", "detail" => detail} = step, %{} = egress),
    do: %{step | "detail" => Map.put(detail || %{}, "egress", egress)}

  defp with_egress(step, _egress), do: step

  defp outcome(%{"confirm" => tool}) when is_binary(tool), do: "confirm"
  defp outcome(%{"stopped_at" => step}) when is_binary(step), do: "failed"
  defp outcome(_answer), do: "ok"

  defp refusal(%Error{} = error), do: error.data[:reason] || error.data["reason"] || error.message
  defp refusal(%{"message" => message} = error), do: get_in(error, ["data", "reason"]) || message

  defp refusal({:push_failed, {:timeout, _call}}),
    do: "it took longer than #{div(@push_ms, 1000)} seconds"

  defp refusal(reason), do: inspect(reason)

  defp no_pod(base) do
    Map.merge(base, %{
      outcome: "no_pod",
      pod: nil,
      steps: [],
      stopped_at: nil,
      reason:
        "no pod of #{base.profile} is up, and the call is made from one so that it sees the " <>
          "network and the identity its sessions do: start a session on #{base.profile}, or " <>
          "keep a pod warm, and call again"
    })
  end

  # Who called what as which profile, and how it went; never the arguments, never the answer.
  defp record(actor, base, answer) do
    detail = %{
      "server" => base.server,
      "tool" => base.tool,
      "outcome" => answer.outcome,
      "stopped_at" => answer[:stopped_at],
      "pod" => answer[:pod]
    }

    {:ok, _} = Audit.record(actor.subject, "mcp.call", base.profile, detail, kind: "profile")
    :ok
  end
end
