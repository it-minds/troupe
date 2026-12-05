defmodule Troupe.Plane.Assistant.UsageAnalysis do
  @moduledoc """
  The first purpose: a short written reading of where a month's spend went, what of it
  nobody priced, and which ceiling will bind first.

  What the model is handed is the ledger's figures for the period, by model, by profile and
  by team, the totals and the unpriced calls, and the ceilings of the platform, the teams
  and the profiles with a monthly budget, each with what has been spent against it. Never
  a person: no subject, no name, no person's ceiling or spend (a small team's figures could
  name one), no session id and nothing a session said. Teams and profiles are named, as
  the plane names them.
  """

  @behaviour Troupe.Plane.Assistant.Purpose

  import Ecto.Query

  alias Troupe.Plane.Fleet.Profile
  alias Troupe.Plane.Identity.Team
  alias Troupe.Plane.{Ledger, PlatformBudget, Repo}
  alias Troupe.Plane.Ledger.UsageRecord
  alias Troupe.Plane.Sessions.Session

  @impl true
  def name, do: "usage_analysis"

  @impl true
  def label, do: "The plane may read the month's spend"

  @impl true
  def summary,
    do:
      "Whether a platform admin may ask the plane's model for a written reading of a month's spend, from Overview's Ask the plane or admin.assistant.usage."

  @impl true
  def consequence,
    do:
      "The model is handed the ledger's figures by model, profile and team, the unpriced calls and the platform's, teams' and profiles' ceilings: never a person, a session or anything a session said. " <>
        "An answer is kept ten minutes per team and period, so a second ask spends nothing."

  @impl true
  def instructions do
    """
    You read a software platform's spend on language models for its administrator. You are \
    handed one period's figures from the platform's ledger: totals, by model, by profile (a \
    profile is a kind of worker sessions run on) and by team, the calls nobody priced, and \
    the monthly ceilings of the platform, of teams and of profiles with what has been spent \
    against each. Money is in micros: millionths of a US dollar.

    Write a short reading, at most 120 words, in plain sentences without headings or lists: \
    where the spend went, what is unpriced and so counted as free against every ceiling, \
    and which ceiling will bind first at this rate, or that none is close. Say only what \
    the figures show. Write amounts in dollars.
    """
  end

  @impl true
  def schema do
    %{
      "type" => "object",
      "properties" => %{"analysis" => %{"type" => "string"}},
      "required" => ["analysis"],
      "additionalProperties" => false
    }
  end

  @impl true
  def input(%{period: period} = args) do
    team = Map.get(args, :team)
    {from, to} = window(period)
    scope = if team, do: from(u in UsageRecord, where: u.team_id == ^team.id), else: UsageRecord
    rows = from(u in scope, where: u.occurred_at >= ^from and u.occurred_at < ^to)
    by_profile = by_profile(rows)

    {:ok,
     %{
       period: %{
         name: to_string(period),
         from: DateTime.to_iso8601(from),
         to: DateTime.to_iso8601(to)
       },
       scope: if(team, do: "the team #{team.name}", else: "every team"),
       totals: totals(rows),
       by_model: by_model(rows),
       by_profile: by_profile,
       by_team: by_team(rows),
       ceilings: %{
         platform: platform(),
         teams: team_ceilings(team),
         profiles: profile_ceilings(team, by_profile)
       }
     }}
  end

  @doc "The period's start and end: the calendar month in UTC so far, or the one before."
  @spec window(:this_month | :last_month) :: {DateTime.t(), DateTime.t()}
  def window(:this_month), do: {Ledger.month_start(), DateTime.utc_now()}

  def window(:last_month) do
    this = Ledger.month_start()
    {DateTime.shift(this, month: -1), this}
  end

  defp figures(query) do
    select(query, [u], %{
      calls: count(u.id),
      input_tokens: type(coalesce(sum(u.input_tokens), 0), :integer),
      output_tokens: type(coalesce(sum(u.output_tokens), 0), :integer),
      cost_micros: type(coalesce(sum(u.cost_micros), 0), :integer),
      unpriced_calls:
        type(coalesce(sum(fragment("CASE WHEN ? THEN 0 ELSE 1 END", u.priced)), 0), :integer)
    })
  end

  defp totals(rows), do: rows |> figures() |> Repo.one()

  defp by_model(rows) do
    rows
    |> group_by([u], u.model)
    |> figures()
    |> select_merge([u], %{model: u.model})
    |> order_by([u], desc: coalesce(sum(u.cost_micros), 0))
    |> Repo.all()
  end

  # Through the session each charge names, which carries the profile it ran on. The join is
  # how the figure is had; the session's id never leaves this query.
  defp by_profile(rows) do
    from(u in rows, join: s in Session, on: s.id == u.session_id)
    |> group_by([_u, s], s.profile)
    |> figures()
    |> select_merge([_u, s], %{profile: s.profile})
    |> order_by([u], desc: coalesce(sum(u.cost_micros), 0))
    |> Repo.all()
  end

  defp by_team(rows) do
    from(u in rows, left_join: t in Team, on: t.id == u.team_id)
    |> group_by([_u, t], t.name)
    |> figures()
    |> select_merge([_u, t], %{team: t.name})
    |> order_by([u], desc: coalesce(sum(u.cost_micros), 0))
    |> Repo.all()
  end

  defp platform do
    case PlatformBudget.ceiling_micros() do
      nil ->
        nil

      cap ->
        %{
          budget_micros: cap,
          period: "monthly",
          spent_micros: Ledger.platform_totals().spent_micros
        }
    end
  end

  defp team_ceilings(team) do
    teams = if team, do: [team], else: Repo.all(from(t in Team, order_by: t.name))

    for t <- teams, is_integer(t.budget_micros) and t.budget_micros > 0 do
      %{
        team: t.name,
        budget_micros: t.budget_micros,
        period: t.budget_period,
        spent_micros: Ledger.spent_micros(t)
      }
    end
  end

  defp profile_ceilings(team, by_profile) do
    query = from(p in Profile, where: p.budget_micros > 0, order_by: p.name)

    query =
      if team,
        do: where(query, [p], p.name in ^Enum.map(by_profile, & &1.profile)),
        else: query

    for p <- Repo.all(query) do
      %{
        profile: p.name,
        budget_micros: p.budget_micros,
        period: "monthly",
        spent_micros: Ledger.profile_spent_micros(p.name)
      }
    end
  end
end
