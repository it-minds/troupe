defmodule Troupe.Plane.Notifications.Content do
  @moduledoc """
  A session's own words posted to a channel an administrator marked as accepting content
  (#1682): the other path to a channel beside an event's lifecycle, open by the mark alone
  and so also while `chat_channels` is off, which holds back what people choose to be told.

  Every check is made here, whatever a pod or a daemon asked: the owner is active; the
  channel is the organisation's or a team's of the session (on a laptop, of the person),
  marked, with a URL and not gone; a sensitive session (by its row or by the caller's own
  word) only to a channel marked for that too, and never where its profile's
  `sensitive.deny` names the tool; the text fits; the day's limit is not reached. What is
  posted fills `{{summary}}` of the channel's template, escaped as its preset says. A post
  is attempted once: its row is written first, the same call again is answered from the row,
  and nothing is retried. The audit has the channel, the session, the bytes and the outcome,
  never the text, the title or the URL.
  """

  import Ecto.Query

  alias Troupe.Plane.{Audit, Identity, Repo}
  alias Troupe.Plane.Identity.User
  alias Troupe.Plane.Notifications.{ContentPost, Events, Instance, Instances, Template, Webhook}
  alias Troupe.Plane.Sessions.Sensitive
  alias Troupe.Plane.Sessions.Session
  alias Troupe.Protocol.Error

  @tool "post_to_channel"
  @text_chars 3_000
  @title_chars 150
  # Posts in any 24 hours: a session's, which for a run is the run's, and a person's laptops'.
  @per_session 20
  @per_person_laptops 100
  @default_title "A message from an agent"

  @typedoc """
  Who asks: the session's `owner` (`nil` where the plane has none), its row where the plane
  holds one, the `session_id` the call is for, and `via` (`pod`, `laptop`).
  """
  @type caller :: %{
          owner: User.t() | nil,
          session: Session.t() | nil,
          session_id: String.t(),
          via: String.t()
        }

  @doc """
  Post `params` (`channel`, `text`, `title`, `call_id`, `agent`, `sensitive`) for `caller`:
  `{posted: true, channel}`, with `repeated: true` for a call already posted, or the refusal
  or the failure as the caller is told it.
  """
  @spec post(caller(), map()) :: {:ok, map()} | {:error, Error.t()}
  def post(%{owner: %User{active: true} = owner} = caller, params) do
    with {:ok, call_id} <- string(params, "call_id"),
         {:ok, name} <- string(params, "channel") do
      case earlier(owner.subject, caller.session_id, call_id) do
        nil -> first(caller, params, call_id, String.slice(name, 0, 64))
        row -> answered_before(row)
      end
    end
  end

  def post(_caller, _params), do: forbidden("the session's owner may not use this plane")

  @doc "Forget the rows of posts more than thirty days old."
  @spec forget_old() :: non_neg_integer()
  def forget_old do
    before = DateTime.add(DateTime.utc_now(), -30, :day)
    {count, _} = Repo.delete_all(from(p in ContentPost, where: p.inserted_at < ^before))
    count
  end

  defp string(params, key) do
    case params[key] do
      value when is_binary(value) and value != "" -> {:ok, value}
      _none -> {:error, Error.new(:invalid_params, %{field: key, reason: "is needed"})}
    end
  end

  defp earlier(subject, session_id, call_id) do
    Repo.get_by(ContentPost, subject: subject, session_id: session_id, call_id: call_id)
  end

  defp answered_before(%ContentPost{outcome: "posted", channel: channel}),
    do: {:ok, %{"posted" => true, "channel" => channel, "repeated" => true}}

  defp answered_before(%ContentPost{outcome: "failed", reason: reason}), do: unavailable(reason)

  defp answered_before(%ContentPost{}),
    do: unavailable("an earlier attempt may have been posted; it was not sent again")

  defp first(caller, params, call_id, name) do
    text = if is_binary(params["text"]), do: params["text"], else: ""

    with {:ok, instance} <- channel(caller, name),
         :ok <- sensitive(caller, params, instance),
         :ok <- fits(instance, text, params["title"]),
         {:ok, body} <- body(caller, instance, text, params["title"]),
         {:new, row} <- reserve(caller, call_id, instance.name, byte_size(text)) do
      send_once(caller, params, instance, row, body)
    else
      {:earlier, row} ->
        answered_before(row)

      {:refused, word, sentence} ->
        audit(caller, params, name, byte_size(text), "refused", word)
        forbidden(sentence)
    end
  end

  # -- the channel ------------------------------------------------------------------------

  defp channel(caller, name) do
    instance = Instances.get(name)

    cond do
      not theirs?(instance, team_ids(caller)) ->
        unknown(caller, name, "unknown_channel")

      not instance.accepts_content ->
        unknown(caller, name, "not_marked")

      instance.state == "gone" ->
        {:refused, "gone", "#{name} is gone, so nothing can be posted to it"}

      instance.url == nil ->
        {:refused, "no_url", "#{name} has no URL yet, so nothing can be posted to it"}

      true ->
        {:ok, instance}
    end
  end

  # An administrator's channel of the organisation's or of one of `teams`; never a person's own.
  defp theirs?(%Instance{user_id: nil, team_id: team}, teams), do: team == nil or team in teams
  defp theirs?(_none_or_a_persons, _teams), do: false

  # A session of a team posts to that team's channels, a laptop to those of its person's teams.
  defp team_ids(%{via: "pod", session: %Session{team_id: id}}), do: List.wrap(id)
  defp team_ids(%{owner: owner}), do: Enum.map(Identity.teams_for(owner), & &1.id)

  defp unknown(caller, name, word) do
    teams = team_ids(caller)
    sensitive? = marked?(caller)

    taking =
      for %Instance{accepts_content: true, state: "ok", url: url} = i <- Instances.list(),
          url != nil,
          i.team_id == nil or i.team_id in teams,
          not sensitive? or i.accepts_sensitive,
          do: i.name

    sentence =
      case taking do
        [] ->
          "no channel takes posts from this session; an administrator marks one on the " <>
            "console's Notification channels"

        names ->
          "no channel named #{name} takes posts from this session; these do: " <>
            Enum.join(names, ", ")
      end

    {:refused, word, sentence}
  end

  # -- a sensitive session ----------------------------------------------------------------

  defp marked?(%{session: %Session{sensitive_at: at}}) when not is_nil(at), do: true
  defp marked?(_caller), do: false

  # The row can lag the pod, so its own word counts as much as the row's.
  defp sensitive(caller, params, instance) do
    cond do
      not (marked?(caller) or params["sensitive"] == true) ->
        :ok

      caller.session != nil and Sensitive.profile_denies?(caller.session, @tool) ->
        {:refused, "sensitive",
         "this session is sensitive, and its profile does not let it post to a channel"}

      instance.accepts_sensitive ->
        :ok

      true ->
        {:refused, "sensitive",
         "this session is sensitive, and #{instance.name} does not take posts from sensitive sessions"}
    end
  end

  # -- what is posted ---------------------------------------------------------------------

  defp fits(instance, text, title) do
    escaped = String.length(Template.escaped(text, Instances.escape(instance)))

    cond do
      String.trim(text) == "" ->
        {:refused, "empty", "the text is empty"}

      escaped > @text_chars ->
        {:refused, "too_long",
         "the text is #{escaped} characters as #{instance.name} takes it, and a post is at most #{@text_chars}"}

      is_binary(title) and String.length(title) > @title_chars ->
        {:refused, "too_long",
         "the title is #{String.length(title)} characters, and a title is at most #{@title_chars}"}

      true ->
        :ok
    end
  end

  defp body(caller, instance, text, title) do
    session_title = caller.session && caller.session.title

    values =
      %{
        "event" => "message",
        "title" => first_of([title, session_title, @default_title]),
        "summary" => text,
        "link" => if(caller.via == "pod", do: Events.link(caller.session_id), else: ""),
        "team" => instance.team && instance.team.name,
        "session" => caller.session_id,
        "session_title" => session_title,
        "trigger" => "",
        "state" => "",
        "person" => Webhook.person(caller.owner),
        "handle" => "",
        "at" => DateTime.to_iso8601(DateTime.utc_now())
      }
      |> Map.new(fn {key, value} -> {key, quiet(instance, key, value || "")} end)

    case Template.render(Instances.template(instance), values, Instances.escape(instance)) do
      {:ok, body} -> {:ok, body}
      {:error, reason} -> {:refused, "not_marked", "the channel's template: #{reason}"}
    end
  end

  # A title the session has is the plane's and may be long; only a given one is refused.
  defp first_of(candidates) do
    candidates
    |> Enum.find(&(is_binary(&1) and &1 != ""))
    |> String.slice(0, @title_chars)
  end

  # Rocket.Chat reads `@all` and `@here` from plain text, which its escape leaves alone: a
  # zero-width space after the `@` keeps them from calling a room. A template of the
  # channel's own may be a copy of that preset, so it is held to the same.
  defp quiet(%Instance{preset: preset, template: template}, key, value)
       when (preset == "rocketchat" or is_binary(template)) and key != "link",
       do: Regex.replace(~r/@(?=all|here)/i, value, "@\u200B")

  defp quiet(_instance, _key, value), do: value

  # -- at most once, and the day's limit --------------------------------------------------

  # The count and the row in one transaction, one person's at a time.
  defp reserve(caller, call_id, channel, bytes) do
    subject = caller.owner.subject

    {:ok, outcome} =
      Repo.transaction(fn ->
        Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
          "channel_posts:" <> subject
        ])

        case earlier(subject, caller.session_id, call_id) do
          nil -> within_limit(caller, call_id, channel, bytes)
          row -> {:earlier, row}
        end
      end)

    outcome
  end

  defp within_limit(caller, call_id, channel, bytes) do
    subject = caller.owner.subject
    since = DateTime.add(DateTime.utc_now(), -24, :hour)
    day = from(p in ContentPost, where: p.subject == ^subject and p.inserted_at > ^since)

    cond do
      count(where(day, [p], p.session_id == ^caller.session_id)) >= @per_session ->
        {:refused, "limit",
         "this session has made its #{@per_session} posts of the last 24 hours"}

      caller.via == "laptop" and count(where(day, [p], p.via == "laptop")) >= @per_person_laptops ->
        {:refused, "limit",
         "your computers have made their #{@per_person_laptops} posts of the last 24 hours"}

      true ->
        row =
          Repo.insert!(%ContentPost{
            subject: subject,
            session_id: caller.session_id,
            call_id: call_id,
            channel: channel,
            bytes: bytes,
            outcome: "sending",
            via: caller.via
          })

        {:new, row}
    end
  end

  defp count(query), do: Repo.aggregate(query, :count)

  defp send_once(caller, params, instance, row, body) do
    case Webhook.post_once(instance, message_id(row), body) do
      :ok ->
        finish(row, "posted", nil)
        audit(caller, params, instance.name, row.bytes, "posted", nil)
        {:ok, %{"posted" => true, "channel" => instance.name}}

      {:error, word, sentence} ->
        finish(row, "failed", sentence)
        audit(caller, params, instance.name, row.bytes, "failed", word)
        unavailable(sentence)
    end
  end

  defp finish(row, outcome, reason) do
    row |> Ecto.Changeset.change(outcome: outcome, reason: reason) |> Repo.update!()
  end

  # One id for one call of one session, so a relay that drops a `webhook-id` it has seen
  # drops a repeat of it.
  defp message_id(%ContentPost{session_id: session_id, call_id: call_id}) do
    digest = :crypto.hash(:sha256, "#{session_id}\n#{call_id}")
    "msg_" <> (digest |> Base.encode16(case: :lower) |> binary_part(0, 32))
  end

  defp audit(caller, params, channel, bytes, outcome, reason) do
    detail =
      %{
        "session" => caller.session_id,
        "agent" => params["agent"],
        "bytes" => bytes,
        "outcome" => outcome,
        "reason" => reason
      }
      |> Map.reject(fn {_key, value} -> is_nil(value) end)

    {:ok, _} = Audit.record(caller.owner.subject, "channel.post", channel, detail)
    :ok
  end

  defp forbidden(reason), do: {:error, Error.new(:forbidden, %{reason: reason})}
  defp unavailable(reason), do: {:error, Error.new(:unavailable, %{reason: reason})}
end
