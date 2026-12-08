defmodule Mix.Tasks.Troupe.Ledger.Reconcile do
  @shortdoc "Compare the plane's ledger with the gateway that did the billing"

  @moduledoc """
  Reconcile a window of the ledger against the LLM gateway's own spend records.

      mix troupe.ledger.reconcile
      mix troupe.ledger.reconcile --days 7
      mix troupe.ledger.reconcile --database-url postgres://…@localhost:5433/troupe_plane
      mix troupe.ledger.reconcile --price-unpriced --days 31
      mix troupe.ledger.reconcile --price-unpriced --days 31 --write

  A check an operator runs, and the second half of a restore drill: a restored database
  has lost whatever was recorded after the backup, and this is what says by how much.

  Reports; never repairs. A job that silently rewrote the ledger to match the gateway
  would destroy the evidence that they disagreed, and which of them is right is a
  question about the incident rather than about the numbers.

  Exits non-zero when the drift is over the threshold, a million micros, so it can be a
  cron job whose failure means something.

  `--price-unpriced` is the one thing it writes, and only with `--write`: the window's
  calls recorded unpriced whose request id the gateway's spend log now prices take that
  figure. Without `--write` it says how many and how much, by team and month, and changes
  nothing; with it, the run is one `ledger.reprice` entry in the audit trail. A call
  recorded with a cost is never touched, and one the gateway still has no cost for stays
  unpriced.
  """

  use Mix.Task

  alias Troupe.Plane.{Ledger, Reconcile, Repo}

  @impl Mix.Task
  def run(argv) do
    {switches, _positional, _invalid} =
      OptionParser.parse(argv,
        strict: [days: :integer, database_url: :string, price_unpriced: :boolean, write: :boolean]
      )

    {:ok, _} = Application.ensure_all_started(:troupe_plane)
    {:ok, _} = Repo.start_link(repo_opts(switches))

    to = DateTime.utc_now()
    from = DateTime.add(to, -(switches[:days] || 1), :day)

    if switches[:price_unpriced] do
      price_unpriced(from, to, switches[:write] == true)
    else
      case Reconcile.fetch(from, to) do
        {:ok, records} -> report(Reconcile.compare(records, from, to))
        {:error, reason} -> Mix.raise("could not reach the gateway: #{inspect(reason)}")
      end
    end
  end

  defp price_unpriced(from, to, write?) do
    with {:ok, records} <- Reconcile.fetch_requests(Ledger.unpriced_records(from, to)),
         {:ok, result} <- Reconcile.price_unpriced(records, from, to, write: write?) do
      Mix.shell().info(priced_report(result))
    else
      {:error, reason} -> Mix.raise("could not price the unpriced calls: #{inspect(reason)}")
    end
  end

  @doc false
  @spec priced_report(map()) :: String.t()
  def priced_report(result) do
    verb = if result.written?, do: "priced", else: "would price"

    header = """
    unpriced calls vs gateway, #{DateTime.to_iso8601(result.from)} .. #{DateTime.to_iso8601(result.to)}

      #{String.pad_trailing(verb, 14)} : #{length(result.calls)} call(s), #{result.total_micros} micros
      still unpriced : #{result.still_unpriced}   (the gateway has no cost for them)
    """

    dry_run = if result.written?, do: [], else: ["  a dry run: nothing is written without --write"]

    teams =
      Enum.map(result.by_team, fn row ->
        "  #{row.team || "(no team)"}  #{row.period}  #{row.calls} call(s)  #{row.cost_micros} micros"
      end)

    calls = Enum.map(result.calls, &"  #{verb}  #{&1.request_id}  #{&1.cost_micros}")

    Enum.join([header | dry_run ++ teams ++ calls], "\n")
  end

  defp report(result) do
    Mix.shell().info("""
    ledger vs gateway, #{DateTime.to_iso8601(result.from)} .. #{DateTime.to_iso8601(result.to)}

      gateway records : #{result.gateway_records}
      ledger records  : #{result.ledger_records}
      missing         : #{length(result.missing)}   (the gateway billed, we did not record)
      extra           : #{length(result.extra)}   (we recorded, the gateway did not bill)
      mismatched      : #{length(result.mismatched)}   (both have it, costs differ)
      drift           : #{result.drift_micros} micros (threshold #{result.threshold_micros})
    """)

    Enum.each(result.missing, &Mix.shell().info("  missing    #{&1.request_id}  #{&1.cost_micros}"))
    Enum.each(result.extra, &Mix.shell().info("  extra      #{&1.request_id}  #{&1.cost_micros}"))

    Enum.each(
      result.mismatched,
      &Mix.shell().info("  mismatched #{&1.request_id}  gateway #{&1.gateway_micros} vs ledger #{&1.ledger_micros}")
    )

    if result.over_threshold? do
      Mix.raise("drift of #{result.drift_micros} micros is over the threshold")
    end
  end

  defp repo_opts(switches) do
    case switches[:database_url] do
      nil -> []
      url -> [url: url]
    end
  end
end
