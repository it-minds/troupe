defmodule Troupe.Client.Notifications do
  @moduledoc """
  What the person chose to be told of, and where, as the plane keeps it (`me.notifications`):
  every event on every channel they may choose, the app and their browsers, the webhook
  channels an administrator made for the organisation or a team of theirs, and their own.
  `/notifications` shows it.

  **Read here, changed elsewhere.** The terminal tells nobody anything with Troupe closed,
  and a choice is the person's to make where they can see what each channel is: the
  Notifications page of the desktop app or the web app, which keeps it with their account.
  Nothing here sets one.

  Asked of the plane this machine is signed in to, as `/profiles` is
  (`Troupe.Client.Profiles.plane/1`); under Local only nothing is asked.
  """

  alias Troupe.Client.{Profiles, Remote}

  @events ~w(waiting turn_ended loop_stopped run_ended run_failed)

  @doc "The events, in the order the plane and every page list them."
  @spec events() :: [String.t()]
  def events, do: @events

  @doc """
  The person's choices: `%{channels: [%{name, label, where, state}], on: %{{event, name} =>
  boolean}}`, each channel in the plane's order, the two built in first.
  """
  @spec choices(Troupe.Client.origin() | nil) :: {:ok, map()} | {:error, term()}
  def choices(origin \\ nil) do
    with {:ok, plane} <- Profiles.plane(origin),
         {:ok, answer} <- Remote.notification_choices(plane) do
      {:ok, read(answer)}
    end
  end

  @doc "`me.notifications`'s answer as the page reads it."
  @spec read(map()) :: map()
  def read(answer) do
    hooks = Map.new(List.wrap(answer["webhooks"]), &{&1["name"], &1})
    names = List.wrap(answer["instances"] || answer["kinds"])

    on =
      for %{"event" => event, "channels" => channels} <- List.wrap(answer["events"]),
          {name, value} <- channels,
          is_boolean(value),
          into: %{},
          do: {{event, name}, value}

    %{channels: Enum.map(names, &channel(&1, hooks[&1])), on: on}
  end

  defp channel("app", _hook),
    do: %{name: "app", label: "app", where: "an app of yours that is open", state: "ok"}

  defp channel("push", _hook),
    do: %{name: "push", label: "browsers", where: "your browsers, with the app closed", state: "ok"}

  defp channel(name, %{"scope" => "person"} = hook),
    do: %{
      name: name,
      label: hook["label"] || label(name),
      where: "yours, posting to #{hook["host"] || "nowhere yet"}",
      state: hook["state"]
    }

  defp channel(name, %{"scope" => "team"} = hook),
    do: %{
      name: name,
      label: name,
      where: "the team #{hook["team"]}'s chat channel",
      state: hook["state"]
    }

  defp channel(name, hook),
    do: %{
      name: name,
      label: name,
      where: "the organisation's chat channel",
      state: (hook || %{})["state"] || "ok"
    }

  defp label(name), do: name |> String.split(".", parts: 2) |> hd()

  @doc "An event as a row says it."
  @spec event_words(String.t()) :: String.t()
  def event_words("waiting"), do: "Waiting for you"
  def event_words("turn_ended"), do: "A turn finished or failed"
  def event_words("loop_stopped"), do: "A loop stopped"
  def event_words("run_ended"), do: "A trigger's run ended"
  def event_words("run_failed"), do: "A trigger's run failed"
  def event_words(event), do: event

  @doc "Why the choices could not be shown, in a sentence."
  @spec refusal(term()) :: String.t()
  def refusal(:unsupported),
    do: "this plane does not keep what you chose to be told of; it is from before me.notifications"

  def refusal(reason), do: Profiles.refusal(reason)
end
