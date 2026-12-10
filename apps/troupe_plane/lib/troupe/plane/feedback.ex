defmodule Troupe.Plane.Feedback do
  @moduledoc """
  Feedback: what a person tells the people who run their plane, from the app they have
  open, and what those people made of it (#1542).

  **A person sends it** with `me.feedback.send`: `general`, or `session`, a report of a
  session they may read, with the turn they sent it from (`seq`). Both carry their words
  and a fact sheet their client filled in: which client and version, the plane's version,
  and for a session its profile and model. A report of a session marked sensitive keeps
  the session's id and the words and nothing else, whatever the client sent.

  **It belongs to a team**: a session report to the session's, general feedback to the
  team the client named, which must be one of the person's, or to their only team. Where
  there is none, only a platform admin sees it. A team admin sees their teams' rows.

  **An administrator works it**: `new` until somebody opens it, then `read`; `raised` once
  they opened an issue for it themselves and pasted its address back; `closed`. The plane
  sends nothing anywhere for it and holds no credential to: the issue is opened by the
  administrator, in their own browser, from a link the console builds. The person is told
  when it is raised, with the address, and when it is closed, as the plane tells them of a
  run (`Troupe.Plane.Notifications.Events`), under their own choices for `feedback`.

  **It outlives its session**: the session is named by its id, never referred to, so an
  erased session leaves the row and the row says the session is gone. It is kept for the
  days `feedback_keep_days` says, every row; 0, the default, keeps it until somebody
  changes that.
  """

  import Ecto.Query

  alias Troupe.Plane.Feedback.Entry
  alias Troupe.Plane.{Identity, Repo, Sessions, Settings}
  alias Troupe.Plane.Identity.{Team, User}
  alias Troupe.Plane.Notifications.Deliveries
  alias Troupe.Plane.Sessions.Session
  alias Troupe.Protocol.{Error, Text}

  @kinds ~w(general session)
  @states ~w(new read raised closed)
  @facts ~w(client client_version plane_version profile model)
  @text_limit 8000
  @fact_limit 200
  @url_limit 300

  @doc "What a person may send: general feedback, or a report of a session."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc "Where a row stands, in the order an administrator works it."
  @spec states() :: [String.t()]
  def states, do: @states

  @doc "The facts a client may put in the sheet, each a string."
  @spec facts() :: [String.t()]
  def facts, do: @facts

  # -- a person's -------------------------------------------------------------

  @doc """
  What `me.feedback.send` does: `user` sends `params` (`kind`, `text`, `facts`, and for a
  session report `session_id` and `seq`; for general feedback, `team` where they have
  several). Answers the row's id, kind and state.
  """
  @spec submit(User.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def submit(%User{id: nil}, _params),
    do: {:error, Error.new(:forbidden, %{reason: "a service principal sends no feedback"})}

  def submit(%User{} = user, params) when is_map(params) do
    with {:ok, kind} <- kind(params["kind"]),
         {:ok, text} <- text(params["text"]),
         {:ok, facts} <- facts_of(params["facts"]),
         {:ok, about} <- about(kind, user, params) do
      entry =
        Repo.insert!(%Entry{
          team_id: about.team_id,
          user_id: user.id,
          subject: user.subject,
          kind: kind,
          session_id: about.session_id,
          seq: if(about.sensitive, do: nil, else: about.seq),
          text: text,
          facts: if(about.sensitive, do: %{}, else: facts),
          state: "new"
        })

      {:ok,
       %{
         "feedback" => %{
           "id" => entry.id,
           "kind" => entry.kind,
           "state" => entry.state,
           "at" => DateTime.to_iso8601(entry.inserted_at)
         }
       }}
    end
  end

  def submit(_user, _params), do: refused("params", "is an object of kind, text and facts")

  # -- an administrator's -----------------------------------------------------

  @doc """
  The rows of the teams `scope` names, every row for `:all`: new first, then newest
  first, narrowed by `filters` (`team`, `kind`, `state`, each optional).
  """
  @spec list(:all | [String.t()], map()) :: {:ok, [map()]} | {:error, Error.t()}
  def list(scope, filters \\ %{}) do
    with {:ok, query} <- filtered(scoped(from(f in Entry, as: :feedback), scope), filters) do
      entries =
        Repo.all(
          from(f in query,
            order_by: [desc: f.state == "new", desc: f.inserted_at, asc: f.id],
            limit: 500
          )
        )

      {:ok, rows(entries)}
    end
  end

  @doc "One row of the teams `scope` names, or `not_found`, for a row of another team too."
  @spec fetch(:all | [String.t()], term()) :: {:ok, Entry.t()} | {:error, Error.t()}
  def fetch(scope, id) when is_binary(id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %Entry{} = entry <- Repo.one(from(f in scoped(Entry, scope), where: f.id == ^uuid)) do
      {:ok, entry}
    else
      _none -> {:error, Error.new(:not_found, %{feedback: id})}
    end
  end

  def fetch(_scope, _id), do: refused("id", "is a row's id, as admin.feedback.list gives it")

  @doc """
  Mark `entry` `read` or `closed` as `subject`, `raised` with the issue's address. A row
  already in that state is answered as it is. A row raised or closed tells its person.
  Answers `{entry, before}`.
  """
  @spec mark(Entry.t(), String.t(), String.t(), String.t() | nil) ::
          {:ok, {Entry.t(), Entry.t()}} | {:error, Error.t()}
  def mark(entry, state, subject, issue_url \\ nil)

  def mark(%Entry{} = entry, "raised", subject, url) do
    with {:ok, url} <- issue_url(url) do
      if entry.state == "raised" and entry.issue_url == url,
        do: {:ok, {entry, entry}},
        else: changed(entry, %{state: "raised", issue_url: url}, subject)
    end
  end

  def mark(%Entry{state: state} = entry, state, _subject, _url) when state in ~w(read closed),
    do: {:ok, {entry, entry}}

  def mark(%Entry{} = entry, state, subject, _url) when state in ~w(read closed),
    do: changed(entry, %{state: state}, subject)

  def mark(_entry, _state, _subject, _url), do: refused("state", "is read or closed")

  @doc "A row as an administrator reads it."
  @spec row(Entry.t()) :: map()
  def row(%Entry{} = entry), do: hd(rows([entry]))

  @doc "How many days a row is kept: the setting `feedback_keep_days`, 0 for always."
  @spec kept_days() :: non_neg_integer()
  def kept_days, do: Settings.get("feedback_keep_days") || 0

  @doc "Remove the rows older than `feedback_keep_days`; none while it is 0. Answers how many."
  @spec sweep(DateTime.t()) :: non_neg_integer()
  def sweep(now \\ DateTime.utc_now()) do
    case kept_days() do
      days when is_integer(days) and days > 0 ->
        cutoff = DateTime.add(now, -days * 86_400)
        {deleted, _} = Repo.delete_all(from(f in Entry, where: f.inserted_at < ^cutoff))
        deleted

      _off ->
        0
    end
  end

  # -- the rows ---------------------------------------------------------------

  defp rows(entries) do
    teams = names_of(Team, :name, Enum.map(entries, & &1.team_id))
    people = people(Enum.map(entries, & &1.subject))
    gone = erased(Enum.map(entries, & &1.session_id))

    Enum.map(entries, fn entry ->
      %{
        "id" => entry.id,
        "team" => Map.get(teams, entry.team_id),
        "person" => entry.subject,
        "person_name" => Map.get(people, entry.subject),
        "kind" => entry.kind,
        "session_id" => entry.session_id,
        "seq" => entry.seq,
        "session_erased" =>
          is_binary(entry.session_id) and MapSet.member?(gone, entry.session_id),
        "text" => entry.text,
        "facts" => entry.facts,
        "state" => entry.state,
        "issue_url" => entry.issue_url,
        "handled_by" => entry.handled_by,
        "handled_at" => entry.handled_at && DateTime.to_iso8601(entry.handled_at),
        "at" => DateTime.to_iso8601(entry.inserted_at)
      }
    end)
  end

  defp names_of(schema, field, ids) do
    case Enum.uniq(Enum.reject(ids, &is_nil/1)) do
      [] ->
        %{}

      ids ->
        Map.new(
          Repo.all(from(r in schema, where: r.id in ^ids, select: {r.id, field(r, ^field)}))
        )
    end
  end

  defp people(subjects) do
    Map.new(
      Repo.all(
        from(u in User,
          where: u.subject in ^Enum.uniq(subjects) and not is_nil(u.display_name),
          select: {u.subject, u.display_name}
        )
      )
    )
  end

  # The sessions named that the plane no longer has, or has erased or is erasing.
  defp erased(ids) do
    named = ids |> Enum.reject(&is_nil/1) |> Enum.uniq()

    kept =
      Repo.all(
        from(s in Session,
          where: s.id in ^named and s.state not in ["erasure_pending", "erased"],
          select: s.id
        )
      )

    MapSet.new(named -- kept)
  end

  defp scoped(query, :all), do: query

  defp scoped(query, teams) when is_list(teams) do
    from(f in query,
      join: t in Team,
      on: t.id == f.team_id,
      where: t.name in ^teams
    )
  end

  defp filtered(query, filters) when is_map(filters) do
    Enum.reduce_while(~w(team kind state), {:ok, query}, fn key, {:ok, query} ->
      case filter(query, key, Map.get(filters, key)) do
        {:ok, query} -> {:cont, {:ok, query}}
        error -> {:halt, error}
      end
    end)
  end

  defp filtered(query, _filters), do: {:ok, query}

  defp filter(query, _key, value) when value in [nil, ""], do: {:ok, query}

  defp filter(query, "team", team) when is_binary(team) do
    {:ok,
     from(f in query,
       where: f.team_id in subquery(from(t in Team, where: t.name == ^team, select: t.id))
     )}
  end

  defp filter(query, "kind", kind) when kind in @kinds,
    do: {:ok, from(f in query, where: f.kind == ^kind)}

  defp filter(query, "state", state) when state in @states,
    do: {:ok, from(f in query, where: f.state == ^state)}

  defp filter(_query, "team", _team), do: refused("team", "is a team's name")
  defp filter(_query, "kind", _kind), do: refused("kind", "is one of #{Enum.join(@kinds, ", ")}")

  defp filter(_query, "state", _state),
    do: refused("state", "is one of #{Enum.join(@states, ", ")}")

  defp changed(%Entry{} = before, fields, subject) do
    entry =
      before
      |> Ecto.Changeset.change(
        Map.merge(fields, %{handled_by: subject, handled_at: DateTime.utc_now()})
      )
      |> Repo.update!()

    tell(entry)
    {:ok, {entry, before}}
  end

  # The person is told of a row raised, with the issue's address, and of one closed.
  defp tell(%Entry{state: state, subject: subject} = entry)
       when state in ~w(raised closed) and is_binary(subject) do
    Deliveries.tell(
      %{
        "id" => "feedback:#{entry.id}:#{state}",
        "event" => "feedback",
        "session_id" => entry.session_id,
        "team" => Map.get(names_of(Team, :name, [entry.team_id]), entry.team_id),
        "trigger" => nil,
        "state" => state,
        "reason" => nil,
        "link" => if(state == "raised", do: entry.issue_url),
        "at" => DateTime.to_iso8601(entry.handled_at)
      },
      [subject]
    )
  end

  defp tell(_entry), do: :ok

  # -- what a person sends ----------------------------------------------------

  defp kind(kind) when kind in @kinds, do: {:ok, kind}
  defp kind(_kind), do: refused("kind", "is one of #{Enum.join(@kinds, ", ")}")

  defp text(text) when is_binary(text) do
    trimmed = String.trim(text)

    cond do
      trimmed == "" -> refused("text", "is not empty")
      byte_size(trimmed) > @text_limit -> refused("text", "is at most #{@text_limit} bytes")
      true -> {:ok, trimmed}
    end
  end

  defp text(_text), do: refused("text", "is a string")

  defp facts_of(nil), do: {:ok, %{}}

  defp facts_of(facts) when is_map(facts) do
    Enum.reduce_while(facts, {:ok, %{}}, fn
      {key, value}, {:ok, kept} when key in @facts and is_binary(value) ->
        {:cont, {:ok, Map.put(kept, key, Text.cut(String.trim(value), @fact_limit))}}

      {key, nil}, {:ok, kept} when key in @facts ->
        {:cont, {:ok, kept}}

      {key, _value}, _kept when key in @facts ->
        {:halt, refused("facts", "#{key} is a string")}

      {key, _value}, _kept ->
        {:halt, refused("facts", "#{key} is not one of #{Enum.join(@facts, ", ")}")}
    end)
  end

  defp facts_of(_facts), do: refused("facts", "is an object of #{Enum.join(@facts, ", ")}")

  # A session report: a session the person may read, which the plane has and has not
  # erased; it belongs to the session's team.
  defp about("session", %User{} = user, params) do
    with {:ok, seq} <- seq(params["seq"]),
         %Session{} = session <- session(params["session_id"]),
         true <- user.subject in Sessions.readers(session) do
      {:ok,
       %{
         team_id: session.team_id,
         session_id: session.id,
         seq: seq,
         sensitive: not is_nil(session.sensitive_at)
       }}
    else
      {:error, %Error{}} = error -> error
      _not_theirs -> {:error, Error.new(:not_found, %{session: params["session_id"]})}
    end
  end

  defp about("general", %User{} = user, params) do
    with {:ok, team_id} <- team_of(user, params["team"]) do
      {:ok, %{team_id: team_id, session_id: nil, seq: nil, sensitive: false}}
    end
  end

  defp session(id) when is_binary(id) do
    case Sessions.get(id) do
      %Session{state: state} = session when state not in ["erasure_pending", "erased"] -> session
      _gone -> nil
    end
  end

  defp session(_id), do: nil

  defp seq(nil), do: {:ok, nil}
  defp seq(seq) when is_integer(seq) and seq >= 0, do: {:ok, seq}
  defp seq(_seq), do: refused("seq", "is the turn's sequence number, a whole number")

  # The team named, which must be one of the person's; none named, their only team.
  defp team_of(user, name) when name in [nil, ""] do
    case Identity.teams_for(user) do
      [%Team{id: id}] -> {:ok, id}
      _none_or_several -> {:ok, nil}
    end
  end

  defp team_of(user, name) when is_binary(name) do
    case Enum.find(Identity.teams_for(user), &(&1.name == name)) do
      %Team{id: id} -> {:ok, id}
      nil -> {:error, Error.new(:not_found, %{team: name})}
    end
  end

  defp team_of(_user, _name), do: refused("team", "is the name of a team of yours")

  # An issue's address on GitHub, as its page has it: https://github.com/<owner>/<repo>/issues/<n>.
  defp issue_url(url) when is_binary(url) and byte_size(url) <= @url_limit do
    with %URI{scheme: "https", host: "github.com", path: "/" <> path, query: nil} <-
           URI.parse(String.trim(url)),
         [owner, repo, "issues", number] when owner != "" and repo != "" <-
           String.split(path, "/"),
         {n, ""} when n > 0 <- Integer.parse(number) do
      {:ok, "https://github.com/#{owner}/#{repo}/issues/#{n}"}
    else
      _other -> issue_refused()
    end
  end

  defp issue_url(_url), do: issue_refused()

  defp issue_refused,
    do:
      refused(
        "issue_url",
        "is an issue's address on GitHub, https://github.com/<owner>/<repo>/issues/<number>"
      )

  defp refused(field, reason),
    do: {:error, Error.new(:invalid_params, %{field: field, reason: reason})}
end
