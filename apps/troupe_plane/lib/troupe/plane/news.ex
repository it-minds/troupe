defmodule Troupe.Plane.News do
  @moduledoc """
  Platform news: what an administrator tells everybody in the organisation, in a client
  they have open.

  **A message has a window.** It shows from `show_from` (now, where none is given) until
  `retire_at`, or until an administrator retires it where none is set. So a message is in
  one of three states, worked out from the two times and never stored: `scheduled`,
  `showing` or `retired`.

  **It goes to everybody.** There is no team or person to aim one at: news is the
  organisation's, and a person is shown every message that shows now and that they have
  not put away.

  **A dismissal is the person's, kept here**, so a message read on one machine stays read
  on the next. It changes nothing for anybody else, and an administrator sees only how
  many people dismissed a message, never who.

  **It is operational, not configuration.** A message is written while the plane runs,
  by a person, for a time; no repository holds it, so it is written the same way on a
  plane that reads its configuration from one.

  A change is told to open clients on their watch (`news.changed`): a message written,
  changed or retired to everybody's, a dismissal to that person's. Nothing is sent when a
  time passes, so `me.news` also says when the next message begins to show (`next_at`)
  and a client asks again then; each message carries its `retire_at`, which a client
  holds it to.
  """

  import Ecto.Query

  alias Troupe.Plane.Identity.User
  alias Troupe.Plane.News.{Dismissal, Message}
  alias Troupe.Plane.Repo
  alias Troupe.Protocol.Error

  @tones ~w(info important)
  @topic "news"
  @title_limit 120
  @body_limit 4000
  @fields ~w(title body tone show_from retire_at)

  @doc "The tones a message is written in: `important` is shown so that it must be answered."
  @spec tones() :: [String.t()]
  def tones, do: @tones

  @doc "The fields `put/3` takes of a message, as the admin method's schema declares them."
  @spec fields() :: [String.t()]
  def fields, do: @fields

  # -- a person's -------------------------------------------------------------

  @doc """
  What `me.news` answers: the messages that show now and `user` has not dismissed, the
  important ones first and then the oldest, and when the next one begins to show.
  """
  @spec of(User.t(), DateTime.t()) :: map()
  def of(user, now \\ DateTime.utc_now())

  # A service principal reads no news: there is nobody to show it to.
  def of(%User{id: nil}, _now), do: %{"news" => [], "next_at" => nil}

  def of(%User{id: user_id}, now) do
    unread =
      from(m in Message,
        left_join: d in Dismissal,
        on: d.news_id == m.id and d.user_id == ^user_id,
        where: is_nil(d.id) and (is_nil(m.retire_at) or m.retire_at > ^now)
      )

    showing = Repo.all(from(m in unread, where: m.show_from <= ^now, order_by: [asc: m.show_from]))
    next_at = Repo.one(from(m in unread, where: m.show_from > ^now, select: min(m.show_from)))
    names = names(Enum.map(showing, & &1.created_by))

    %{
      "news" =>
        showing
        |> Enum.sort_by(&(&1.tone != "important"))
        |> Enum.map(&shown(&1, names)),
      "next_at" => next_at && DateTime.to_iso8601(next_at)
    }
  end

  @doc """
  `user` has read the message `id` and put it away. Answers as `of/1` does, after, and
  tells the person's other open clients. A message that has not begun to show is not
  there to dismiss.
  """
  @spec dismiss(User.t(), term()) :: {:ok, map()} | {:error, Error.t()}
  def dismiss(%User{id: nil}, _id),
    do: {:error, Error.new(:forbidden, %{reason: "a service principal reads no news"})}

  def dismiss(%User{} = user, id) do
    now = DateTime.utc_now()

    case fetch(id) do
      {:ok, %Message{} = message} ->
        if DateTime.compare(message.show_from, now) == :gt do
          {:error, Error.new(:not_found, %{news: id})}
        else
          Repo.insert!(%Dismissal{news_id: message.id, user_id: user.id},
            on_conflict: :nothing,
            conflict_target: [:user_id, :news_id]
          )

          broadcast({:news_changed, user.subject})
          {:ok, of(user)}
        end

      error ->
        error
    end
  end

  # -- an administrator's -----------------------------------------------------

  @doc """
  Every message, the ones showing first, then those scheduled, then the retired, each
  newest first, with its state and how many people dismissed it.
  """
  @spec list(DateTime.t()) :: [map()]
  def list(now \\ DateTime.utc_now()) do
    counts =
      Map.new(
        Repo.all(from(d in Dismissal, group_by: d.news_id, select: {d.news_id, count(d.id)}))
      )

    Message
    |> Repo.all()
    |> Enum.map(&row(&1, now, Map.get(counts, &1.id, 0)))
    |> Enum.sort_by(&{order(&1["state"]), &1["show_from"]}, fn {a, at}, {b, bt} ->
      a < b or (a == b and at >= bt)
    end)
  end

  @doc """
  Write a message, or change one: `id` nil makes it, from `attrs` with a title; an `id`
  changes only the keys `attrs` holds, and a `retire_at` of null takes its end away.
  Answers `{message, before}`, `before` nil for a new one, and tells every open client.
  """
  @spec put(String.t(), String.t() | nil, map(), DateTime.t()) ::
          {:ok, {Message.t(), Message.t() | nil}} | {:error, Error.t()}
  def put(subject, id, attrs, now \\ DateTime.utc_now())

  def put(subject, nil, attrs, now) when is_map(attrs) do
    with {:ok, fields} <- checked(attrs, now, %Message{show_from: now}),
         :ok <- titled(fields) do
      message =
        %Message{show_from: now, created_by: subject, updated_by: subject}
        |> Map.merge(fields)
        |> Repo.insert!()

      broadcast({:news_changed, :everyone})
      {:ok, {message, nil}}
    end
  end

  def put(subject, id, attrs, now) when is_map(attrs) do
    with {:ok, %Message{} = before} <- fetch(id),
         {:ok, fields} <- checked(attrs, now, before) do
      message =
        before
        |> Ecto.Changeset.change(Map.put(fields, :updated_by, subject))
        |> Repo.update!()

      broadcast({:news_changed, :everyone})
      {:ok, {message, before}}
    end
  end

  def put(_subject, _id, _attrs, _now),
    do: refused("attrs", "is an object of title, body, tone, show_from and retire_at")

  @doc """
  Retire a message now, whether it shows or is still to: nobody is shown it from here on.
  One already retired is left as it is. Answers `{message, before}`.
  """
  @spec retire(String.t(), term(), DateTime.t()) ::
          {:ok, {Message.t(), Message.t()}} | {:error, Error.t()}
  def retire(subject, id, now \\ DateTime.utc_now()) do
    with {:ok, %Message{} = before} <- fetch(id) do
      if state(before, now) == "retired" do
        {:ok, {before, before}}
      else
        message =
          before
          |> Ecto.Changeset.change(%{retire_at: now, updated_by: subject})
          |> Repo.update!()

        broadcast({:news_changed, :everyone})
        {:ok, {message, before}}
      end
    end
  end

  @doc "Where a message stands at `now`: `scheduled`, `showing` or `retired`."
  @spec state(Message.t(), DateTime.t()) :: String.t()
  def state(%Message{show_from: from, retire_at: retire}, now) do
    cond do
      retire && DateTime.compare(retire, now) != :gt -> "retired"
      DateTime.compare(from, now) == :gt -> "scheduled"
      true -> "showing"
    end
  end

  @doc "A message as an administrator's list has it."
  @spec row(Message.t(), DateTime.t(), non_neg_integer()) :: map()
  def row(%Message{} = message, now \\ DateTime.utc_now(), dismissed \\ 0) do
    %{
      "id" => message.id,
      "title" => message.title,
      "body" => message.body,
      "tone" => message.tone,
      "show_from" => DateTime.to_iso8601(message.show_from),
      "retire_at" => message.retire_at && DateTime.to_iso8601(message.retire_at),
      "state" => state(message, now),
      "dismissed" => dismissed,
      "created_by" => message.created_by,
      "created_at" => DateTime.to_iso8601(message.inserted_at),
      "updated_by" => message.updated_by,
      "updated_at" => DateTime.to_iso8601(message.updated_at)
    }
  end

  @doc """
  Hear the news change: a watch subscribes, and is sent `{:news_changed, :everyone}` when
  a message is written, changed or retired and `{:news_changed, subject}` when that person
  dismissed one, on every replica.
  """
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Phoenix.PubSub.subscribe(Troupe.Plane.PubSub, @topic)

  defp broadcast(message), do: Phoenix.PubSub.broadcast(Troupe.Plane.PubSub, @topic, message)

  defp order("showing"), do: 0
  defp order("scheduled"), do: 1
  defp order(_retired), do: 2

  # A message as the person it is shown to reads it: who wrote it by name, never how many
  # others put it away.
  defp shown(%Message{} = message, names) do
    %{
      "id" => message.id,
      "title" => message.title,
      "body" => message.body,
      "tone" => message.tone,
      "show_from" => DateTime.to_iso8601(message.show_from),
      "retire_at" => message.retire_at && DateTime.to_iso8601(message.retire_at),
      "by" => Map.get(names, message.created_by)
    }
  end

  defp names([]), do: %{}

  defp names(subjects) do
    Map.new(
      Repo.all(
        from(u in User,
          where: u.subject in ^subjects and not is_nil(u.display_name),
          select: {u.subject, u.display_name}
        )
      )
    )
  end

  defp fetch(id) when is_binary(id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %Message{} = message <- Repo.get(Message, uuid) do
      {:ok, message}
    else
      _none -> {:error, Error.new(:not_found, %{news: id})}
    end
  end

  defp fetch(_id), do: refused("id", "is a message's id, as the list gives it")

  # The keys sent, each checked, as the fields of a message; the times against each other
  # as they will stand, `current` giving the one not sent.
  defp checked(attrs, now, %Message{} = current) do
    with :ok <- known(attrs),
         {:ok, fields} <- each(attrs, now) do
      from = Map.get(fields, :show_from, current.show_from)
      retire = Map.get(fields, :retire_at, current.retire_at)

      if retire && DateTime.compare(retire, from) != :gt,
        do: refused("retire_at", "is after show_from"),
        else: {:ok, fields}
    end
  end

  defp known(attrs) do
    case Map.keys(attrs) -- @fields do
      [] -> :ok
      [key | _] -> refused(to_string(key), "is not a field of a message")
    end
  end

  defp each(attrs, now) do
    Enum.reduce_while(attrs, {:ok, %{}}, fn {key, value}, {:ok, fields} ->
      case field(key, value, now) do
        {:ok, checked} -> {:cont, {:ok, Map.put(fields, String.to_existing_atom(key), checked)}}
        error -> {:halt, error}
      end
    end)
  end

  defp field("title", value, _now) when is_binary(value) do
    title = String.trim(value)

    cond do
      title == "" -> refused("title", "is not empty")
      String.length(title) > @title_limit -> refused("title", "is at most #{@title_limit} characters")
      String.contains?(title, ["\n", "\r"]) -> refused("title", "is one line")
      true -> {:ok, title}
    end
  end

  defp field("title", _value, _now), do: refused("title", "is a string")

  defp field("body", value, _now) when is_binary(value) do
    if byte_size(value) > @body_limit,
      do: refused("body", "is at most #{@body_limit} bytes"),
      else: {:ok, String.trim(value)}
  end

  defp field("body", _value, _now), do: refused("body", "is a string of Markdown")

  defp field("tone", value, _now) when value in @tones, do: {:ok, value}
  defp field("tone", _value, _now), do: refused("tone", "is one of #{Enum.join(@tones, ", ")}")

  # No time, or null, is now: a message with nothing said shows at once.
  defp field("show_from", nil, now), do: {:ok, now}
  defp field("show_from", value, _now), do: time("show_from", value)

  defp field("retire_at", nil, _now), do: {:ok, nil}
  defp field("retire_at", value, _now), do: time("retire_at", value)

  defp time(name, value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> {:ok, at |> DateTime.shift_zone!("Etc/UTC") |> usec()}
      _error -> refused(name, "is a time as ISO 8601 with its offset, as 2026-12-24T08:00:00Z")
    end
  end

  defp time(name, _value),
    do: refused(name, "is a time as ISO 8601 with its offset, as 2026-12-24T08:00:00Z")

  defp usec(%DateTime{microsecond: {micro, _precision}} = at), do: %{at | microsecond: {micro, 6}}

  defp titled(%{title: _title}), do: :ok
  defp titled(_fields), do: refused("title", "is needed for a new message")

  defp refused(field, reason),
    do: {:error, Error.new(:invalid_params, %{field: field, reason: reason})}
end
