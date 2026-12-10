defmodule Troupe.Plane.Reconcile do
  @moduledoc """
  Checking the ledger against the gateway that did the billing.

  Two records of the same spend, kept by two systems for different reasons: the gateway
  bills, and the plane budgets. They are supposed to agree, and `mix troupe.ledger.reconcile`
  says so or says by how much they do not.

  Drift is not one thing, so it is not reported as one number:

  * **missing** — the gateway billed a request the ledger never recorded. The usual cause
    is a worker that could not reach the plane and whose queued report was dropped, and
    it is the direction that *understates* a team's spend, which is the one that matters
    for a budget.
  * **extra** — the ledger has a request the gateway does not. A worker recorded a call
    the gateway never saw, which usually means a retry counted twice.
  * **unmetered** — the ledger has a call whose id it made up, because the log it was
    folded out of was written before a gateway told anyone what a call cost. Those
    carry tokens and a cost of zero, and they are counted separately from `extra`
    because nothing went wrong: the gateway is right not to have them, and the drift
    they represent is a cost that was never recorded rather than one recorded twice.
  * **mismatched** — both have it and disagree about the cost.

  The comparison is by gateway request id, which is why every usage record carries one
  and the column is unique: it is the only identifier both systems share, and reconciling
  by timestamp and amount would make two identical calls a second apart indistinguishable.

  Reported rather than repaired. A job that silently rewrote the ledger to match the
  gateway would destroy the evidence that they disagreed, and which of them is right is
  a question about the incident rather than about the numbers.

  An unpriced call is not a disagreement: the ledger recorded that nobody said what it
  cost. `price_unpriced/4` gives such a call the gateway's figure once the gateway's
  spend log has one, says what it would change before it writes, and records each run
  that writes in the audit trail. A call with a cost is never touched by it.
  """

  import Ecto.Query

  alias Troupe.Plane.Assistant.Client
  alias Troupe.Plane.{Audit, Ledger, Repo}
  alias Troupe.Plane.Ledger.UsageRecord

  require Logger

  @default_threshold_micros 1_000_000

  @doc """
  Compare a window of the ledger against the gateway's records.

  `records` is what the gateway says, as `[%{"request_id", "cost_micros", ...}]` — fetched
  by `fetch/2` in a cluster, passed in by a test.
  """
  @spec compare([map()], DateTime.t(), DateTime.t(), keyword()) :: map()
  def compare(gateway_records, from, to, opts \\ []) do
    gateway = index_by_request_id(gateway_records)
    ours = ledger_in(from, to)

    gateway_ids = gateway |> Map.keys() |> MapSet.new()
    our_ids = ours |> Map.keys() |> MapSet.new()

    {unmetered, extra} =
      our_ids
      |> MapSet.difference(gateway_ids)
      |> Enum.split_with(&unmetered?/1)

    missing = MapSet.difference(gateway_ids, our_ids)
    mismatched = mismatches(MapSet.intersection(gateway_ids, our_ids), gateway, ours)

    report(%{
      from: from,
      to: to,
      gateway_records: map_size(gateway),
      ledger_records: map_size(ours),
      missing: summarise(missing, gateway),
      extra: summarise(extra, ours),
      unmetered: summarise(unmetered, ours),
      mismatched: mismatched,
      threshold_micros: Keyword.get(opts, :threshold_micros, @default_threshold_micros)
    })
  end

  defp report(result) do
    drift =
      Enum.sum(Enum.map(result.missing, & &1.cost_micros)) +
        Enum.sum(Enum.map(result.extra, & &1.cost_micros)) +
        Enum.sum(Enum.map(result.mismatched, &abs(&1.gateway_micros - &1.ledger_micros)))

    result
    |> Map.put(:drift_micros, drift)
    |> Map.put(:clean?, drift == 0)
    |> Map.put(:over_threshold?, drift > result.threshold_micros)
    |> tap(&log/1)
  end

  defp log(%{clean?: true} = result) do
    Logger.info(
      "troupe plane: ledger reconciled clean over #{result.gateway_records} record(s)" <>
        unmetered_note(result)
    )
  end

  defp log(result) do
    level = if result.over_threshold?, do: :error, else: :warning

    Logger.log(
      level,
      "troupe plane: ledger drift of #{result.drift_micros} micros — " <>
        "#{length(result.missing)} missing, #{length(result.extra)} extra, " <>
        "#{length(result.mismatched)} mismatched, " <>
        "#{length(result.unmetered)} unmetered"
    )
  end

  defp unmetered_note(%{unmetered: []}), do: ""

  defp unmetered_note(%{unmetered: unmetered}) do
    ", with #{length(unmetered)} unmetered call(s) from before the gateway reported cost"
  end

  # The shape `Troupe.Session.Usage` gives a call no gateway named. Matched on the
  # prefix rather than shared as a constant, because `troupe_plane` does not depend on
  # `troupe_core` and a shared module for one prefix would be a worse coupling than a
  # documented one.
  defp unmetered?(request_id), do: String.starts_with?(request_id, "seq:")

  defp mismatches(shared, gateway, ours) do
    shared
    |> Enum.flat_map(fn id ->
      theirs = gateway[id]
      mine = ours[id]

      if cost_of(theirs) == mine.cost_micros do
        []
      else
        [
          %{
            request_id: id,
            gateway_micros: cost_of(theirs),
            ledger_micros: mine.cost_micros,
            session_id: mine.session_id
          }
        ]
      end
    end)
    |> Enum.sort_by(& &1.request_id)
  end

  defp summarise(ids, source) do
    ids
    |> Enum.map(fn id ->
      entry = source[id]

      %{
        request_id: id,
        cost_micros: cost_of(entry),
        session_id: session_of(entry),
        model: model_of(entry)
      }
    end)
    |> Enum.sort_by(& &1.request_id)
  end

  defp cost_of(%UsageRecord{cost_micros: cost}), do: cost
  defp cost_of(%{"cost_micros" => cost}), do: cost
  defp cost_of(_entry), do: 0

  defp session_of(%UsageRecord{session_id: id}), do: id
  defp session_of(%{"session_id" => id}), do: id
  defp session_of(_entry), do: nil

  defp model_of(%UsageRecord{model: model}), do: model
  defp model_of(%{"model" => model}), do: model
  defp model_of(_entry), do: nil

  defp index_by_request_id(records) do
    Map.new(records, fn record ->
      {record["request_id"] || record["gateway_request_id"], record}
    end)
  end

  defp ledger_in(from, to) do
    Repo.all(
      from(u in UsageRecord,
        where: u.occurred_at >= ^from and u.occurred_at < ^to
      )
    )
    |> Map.new(&{&1.gateway_request_id, &1})
  end

  @doc """
  Give the unpriced calls of a window the gateway's figure, where its spend log has one.

  `gateway_records` is what the gateway says, in `compare/4`'s shape; `fetch_requests/2`
  asks it for the unpriced calls by request id. A dry run unless `write: true`, and the
  answer is the same either way: the calls priced (or that would be), by team and month,
  their total, and how many stay unpriced. A figure of zero is no price, as it is what a
  gateway that does not know the model records. A run that writes is one audit entry,
  `ledger.reprice` by `actor`, with the count and the total, kept or lost with the rows.
  """
  @spec price_unpriced([map()], DateTime.t(), DateTime.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def price_unpriced(gateway_records, from, to, opts \\ []) do
    gateway = index_by_request_id(gateway_records)
    rows = Ledger.unpriced_records(from, to)
    teams = Map.new(rows, &{&1.id, &1.team && &1.team.name})
    {priceable, still} = Enum.split_with(rows, &(cost_of(gateway[&1.gateway_request_id]) > 0))
    priced = Enum.map(priceable, &%{&1 | cost_micros: cost_of(gateway[&1.gateway_request_id])})

    if Keyword.get(opts, :write, false) do
      actor = Keyword.get(opts, :actor, "system:ledger.reconcile")
      costs = Enum.map(priced, &{&1.id, &1.cost_micros})

      witness = fn changed ->
        audit(actor, repriced(changed, teams, length(rows) - length(changed), from, to, true))
      end

      with {:ok, changed} <- Ledger.price_unpriced(costs, DateTime.utc_now(), witness) do
        {:ok, repriced(changed, teams, length(rows) - length(changed), from, to, true)}
      end
    else
      {:ok, repriced(priced, teams, length(still), from, to, false)}
    end
  end

  defp repriced(rows, teams, still_unpriced, from, to, written?) do
    calls =
      rows
      |> Enum.map(fn row ->
        %{
          request_id: row.gateway_request_id,
          session_id: row.session_id,
          team: teams[row.id],
          period: Calendar.strftime(row.occurred_at, "%Y-%m"),
          cost_micros: row.cost_micros
        }
      end)
      |> Enum.sort_by(& &1.request_id)

    %{
      from: from,
      to: to,
      written?: written?,
      calls: calls,
      by_team: by_team(calls),
      total_micros: Enum.sum(Enum.map(calls, & &1.cost_micros)),
      still_unpriced: still_unpriced
    }
  end

  defp by_team(calls) do
    calls
    |> Enum.group_by(&{&1.team, &1.period})
    |> Enum.map(fn {{team, period}, group} ->
      %{
        team: team,
        period: period,
        calls: length(group),
        cost_micros: Enum.sum(Enum.map(group, & &1.cost_micros))
      }
    end)
    |> Enum.sort_by(&{&1.team || "", &1.period})
  end

  defp audit(actor, result) do
    detail = %{
      calls: length(result.calls),
      cost_micros: result.total_micros,
      still_unpriced: result.still_unpriced,
      from: DateTime.to_iso8601(result.from),
      to: DateTime.to_iso8601(result.to),
      by_team: result.by_team
    }

    case Audit.record(actor, "ledger.reprice", nil, detail, kind: "ledger") do
      {:ok, _event} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Ask the gateway's spend log for the unpriced calls among `records`, one request id at a
  time, and answer what it has for them in `compare/4`'s shape.

  By request id because a window's spend log is, from LiteLLM, a summary unless asked
  otherwise, and a call has to be matched by its id. A call whose id the plane made up
  (`seq:`) is not asked about: no gateway has it. `:requester` stands in for the gateway,
  `fn request_id, occurred_at -> {:ok, records} | {:error, reason} end`.
  """
  @spec fetch_requests([UsageRecord.t()], keyword()) :: {:ok, [map()]} | {:error, term()}
  def fetch_requests(records, opts \\ []) do
    case Keyword.get(opts, :requester) || configured_requester() do
      nil ->
        {:error, :no_gateway_configured}

      requester when is_function(requester, 2) ->
        records
        |> Enum.reject(&unmetered?(&1.gateway_request_id))
        |> Enum.reduce_while({:ok, []}, fn record, {:ok, found} ->
          ask(requester, record.gateway_request_id, record.occurred_at, found)
        end)
    end
  end

  # Only the record asked about is kept: a gateway that ignored the filter and answered
  # with its whole log must not price one call with another's figure.
  defp ask(requester, request_id, occurred_at, found) do
    case requester.(request_id, occurred_at) do
      {:ok, answered} ->
        {:cont, {:ok, Enum.filter(answered, &(&1["request_id"] == request_id)) ++ found}}

      {:error, reason} ->
        {:halt, {:error, reason}}
    end
  end

  defp configured_requester do
    case Application.get_env(:troupe_plane, :gateway) do
      nil -> nil
      config -> fn request_id, at -> http_request(config, request_id, at) end
    end
  end

  # LiteLLM looks a request up by its id alone; some of its versions want a date range
  # beside it, so the call's own day and the next are sent as well.
  defp http_request(config, request_id, at) do
    day = DateTime.to_date(at)

    spend_get(config, %{
      request_id: request_id,
      start_date: Date.to_iso8601(day),
      end_date: day |> Date.add(1) |> Date.to_iso8601()
    })
  end

  @doc """
  Fetch the gateway's own spend records for a window.

  A LiteLLM-shaped endpoint by default. Injectable, because a reconcile is exactly the
  job somebody wants to run against a different gateway, and because a test needs one it
  controls.
  """
  @spec fetch(DateTime.t(), DateTime.t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def fetch(from, to, opts \\ []) do
    case Keyword.get(opts, :fetcher) || configured_fetcher() do
      nil -> {:error, :no_gateway_configured}
      fetcher when is_function(fetcher, 2) -> fetcher.(from, to)
    end
  end

  defp configured_fetcher do
    case Application.get_env(:troupe_plane, :gateway) do
      nil -> nil
      config -> fn from, to -> http_fetch(config, from, to) end
    end
  end

  # The window is asked for by day, as LiteLLM documents it, and for one row per request:
  # its `summarize` defaults to true, which answers aggregated spend with no request id to
  # compare by. The days are whole, so rows outside the window itself are dropped by their
  # start time, and an answer with a row that has no request id is refused, not compared.
  defp http_fetch(config, from, to) do
    params = %{
      start_date: from |> DateTime.to_date() |> Date.to_iso8601(),
      end_date: to |> DateTime.to_date() |> Date.to_iso8601(),
      summarize: "false"
    }

    with {:ok, records} <- spend_get(config, params) do
      if Enum.any?(records, &is_nil(&1["request_id"])) do
        {:error, :summarised_spend_log}
      else
        {:ok, Enum.filter(records, &within?(&1["occurred_at"], from, to))}
      end
    end
  end

  defp within?(nil, _from, _to), do: true

  defp within?(text, from, to) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> DateTime.compare(at, from) != :lt and DateTime.compare(at, to) == :lt
      {:error, _reason} -> true
    end
  end

  defp spend_get(config, params) do
    options = [
      method: :get,
      url: config[:spend_url] || (config[:base_url] && config[:base_url] <> "/spend/logs"),
      params: params,
      headers: [{"authorization", "Bearer " <> (config[:key] || "")}],
      decode_body: true,
      retry: false
    ]

    case Req.request(options) do
      {:ok, %{status: 200, body: body}} -> {:ok, normalise(body)}
      {:ok, %{status: status, body: body}} -> {:error, {:unexpected_status, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  # Gateways disagree about whether a list is a list or a list under a key, and about
  # what they call a request id. Normalised here so `compare/4` sees one shape.
  defp normalise(body) when is_list(body), do: Enum.map(body, &normalise_record/1)
  defp normalise(%{"data" => data}) when is_list(data), do: normalise(data)
  defp normalise(%{"logs" => logs}) when is_list(logs), do: normalise(logs)
  defp normalise(_body), do: []

  defp normalise_record(record) do
    %{
      "request_id" => record["request_id"] || record["id"] || record["gateway_request_id"],
      "cost_micros" => micros_of(record),
      "session_id" => get_in(record, ["metadata", "troupe_session_id"]) || record["session_id"],
      "model" => record["model"],
      "occurred_at" => occurred_at(record)
    }
  end

  # LiteLLM writes a start time without a zone; it is UTC.
  defp occurred_at(%{"startTime" => text}) when is_binary(text) do
    if String.match?(text, ~r/(Z|[+-]\d\d:?\d\d)\z/), do: text, else: text <> "Z"
  end

  defp occurred_at(_record), do: nil

  # Gateways report money in whole currency units, as a number or a decimal string. Micros
  # are integers here for the reason money is always integers: a budget compared with
  # floats is a budget that is occasionally off by a fraction of a cent for no reason
  # anyone can find. The units are read as digits, as the assistant's stream cost is.
  defp micros_of(%{"cost_micros" => micros}) when is_integer(micros), do: micros

  defp micros_of(record) do
    Client.micros(record["spend"]) || Client.micros(record["cost"]) || 0
  end
end
