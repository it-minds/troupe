defmodule Troupe.Plane.Push do
  @moduledoc """
  Web Push (#1315): a person's browser told what the plane tells them while the app is
  closed, as their watch tells it while the app is open. The built-in channel instance
  `push` (`Troupe.Plane.Notifications.Channel`), reached through
  `Troupe.Plane.Notifications.Deliveries`, which records each delivery and retries.

  **Off unless an administrator turns it on** (`web_push`). Each message goes to the push
  service the browser named when it subscribed: Google's for Chrome, Mozilla's for
  Firefox, Apple's for Safari. Those are hosts outside the deployment, which some
  deployments may not let a plane talk to, so a plane says nothing to any of them until
  somebody decided it may; and every send is held to what a trigger's `notify_url` is
  (`Notify.request/2`): on the egress allowlist, off loopback and the metadata addresses,
  checked again at send and posted to the address the check passed.

  **Lifecycle, never content.** A run's ending carries what `trigger.run_ended` does on the
  watch: which run, trigger and team, the session to open, how it ended, the reasons the
  worker gave and the draft pull request's link. A session's `waiting`, `turn_ended` or
  `loop_stopped` carries the plane's fixed payload (`Troupe.Plane.Notifications.Events`).
  It is encrypted for the browser (RFC 8291, `Push.Message`), and still passes through a
  third party's servers, which is why nothing a session said goes in it.

  **Signed by the plane's own key** (RFC 8292, `Push.Key`), in OpenBao transit and never
  exportable; a browser subscribes with its public half, which `me.push` gives.

  **One attempt per call** (`deliver/3`), to each of the person's browsers: told where one
  push service took it; `gone` where every one answered 404 or 410, which removes those
  subscriptions; a retry where none took it and one may yet (a 5xx, a 429, no answer); and a
  refusal no retry changes where the egress policy or the key says no. The attempts happen
  off the session's and the run's path, so a slow push service changes nothing about them.
  """

  @behaviour Troupe.Plane.Notifications.Channel

  import Ecto.Query

  alias Troupe.Plane.Identity.User
  alias Troupe.Plane.Push.{Key, Message, Subscription}
  alias Troupe.Plane.{Repo, Settings}
  alias Troupe.Plane.Triggers.Notify
  alias Troupe.Protocol.Error

  require Logger

  # What a run's notification carries, and nothing else: `trigger.run_ended`'s fields.
  @told ~w(run_id session_id team trigger state done_reason failed_reason pull_request ended_at problems)

  # What a session's carries: the fixed payload.
  @event ~w(id event session_id team trigger state reason link at)

  # A reason is the worker's sentence; a long one is cut, since a message has 4 KiB.
  @reason_bytes 500

  # How many browsers one person keeps subscribed; the oldest goes past it.
  @most 10

  # What a person may call one.
  @name_bytes 60

  # How long a push service keeps a message for a browser that is offline: a day, after
  # which a run's ending is old news the list says better.
  @ttl_seconds 86_400

  @doc "Whether this plane sends Web Push: the administrator's `web_push`, off by default."
  @spec enabled?() :: boolean()
  def enabled?, do: Settings.get("web_push") == true

  @doc """
  What `me.push` answers: whether push is on, and the key a browser subscribes with,
  `null` while it is off.
  """
  @spec about(keyword()) :: {:ok, map()} | {:error, Error.t()}
  def about(opts \\ []) do
    if enabled?() do
      case Key.public_key(opts) do
        {:ok, key} ->
          {:ok, %{"enabled" => true, "public_key" => key}}

        {:error, reason} ->
          Logger.warning("troupe plane: the Web Push key cannot be read: #{inspect(reason)}")
          {:error, Error.new(:unavailable, %{reason: "the plane's push key cannot be read"})}
      end
    else
      {:ok, %{"enabled" => false, "public_key" => nil}}
    end
  end

  @doc """
  What `me.push` answers for `user`: `about/1`, and the browsers of theirs that take it
  (#1347), each `{id, name, service, added_at}`: what they called it, `null` until they
  did, and the host of its push service, never its endpoint.
  """
  @spec about_for(User.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def about_for(%User{} = user, opts \\ []) do
    with {:ok, about} <- about(opts), do: {:ok, Map.put(about, "devices", devices(user))}
  end

  @doc "The browsers of `user`'s that take Web Push, the newest first."
  @spec devices(User.t()) :: [map()]
  def devices(%User{id: user_id}) do
    from(s in Subscription, where: s.user_id == ^user_id, order_by: [desc: s.inserted_at])
    |> Repo.all()
    |> Enum.map(&device/1)
  end

  defp device(%Subscription{} = s) do
    %{
      "id" => s.id,
      "name" => s.name,
      "service" => URI.parse(s.endpoint).host,
      "added_at" => DateTime.to_iso8601(s.inserted_at)
    }
  end

  @doc """
  Keep a browser's subscription for `user`: `endpoint` and `keys: {p256dh, auth}`, as the
  browser's `PushSubscription.toJSON()` gives them, and the `name` the person gives it, if
  any. The endpoint is a browser's, so one another person subscribed with is theirs no
  longer. Answers its `id`.
  """
  @spec subscribe(User.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def subscribe(%User{} = user, params) do
    with :ok <- switched_on(),
         {:ok, endpoint} <- endpoint(params["endpoint"]),
         {:ok, p256dh, auth} <- keys(params["keys"]),
         {:ok, name} <- name(params["name"]) do
      now = DateTime.utc_now()
      named = if name, do: [name: name], else: []

      kept =
        Repo.insert!(
          %Subscription{
            user_id: user.id,
            endpoint: endpoint,
            p256dh: p256dh,
            auth: auth,
            name: name
          },
          on_conflict: [
            set: [user_id: user.id, p256dh: p256dh, auth: auth, updated_at: now] ++ named
          ],
          conflict_target: :endpoint,
          returning: [:id]
        )

      prune(user)
      {:ok, %{"subscribed" => true, "id" => kept.id}}
    end
  end

  @doc """
  Name one of `user`'s browsers (`me.push.device.set {id, name}`): one line of at most
  #{@name_bytes} bytes, an empty one clearing it. Answers the browsers as `devices/1` lists them.
  """
  @spec name_device(User.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def name_device(%User{} = user, params) do
    with {:ok, id} <- device_id(params["id"]),
         {:ok, name} <- name(params["name"]) do
      case Repo.update_all(
             from(s in Subscription, where: s.user_id == ^user.id and s.id == ^id),
             set: [name: name, updated_at: DateTime.utc_now()]
           ) do
        {0, _} -> {:error, Error.new(:not_found, %{device: id})}
        {_one, _} -> {:ok, %{"devices" => devices(user)}}
      end
    end
  end

  @doc """
  Forget one of `user`'s browsers, by its `endpoint` or by its `id`: nothing more is pushed
  to it. Another person's is left alone.
  """
  @spec unsubscribe(User.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def unsubscribe(%User{} = user, %{"endpoint" => endpoint}) when is_binary(endpoint) do
    {removed, _} =
      Repo.delete_all(
        from(s in Subscription, where: s.user_id == ^user.id and s.endpoint == ^endpoint)
      )

    {:ok, %{"removed" => removed > 0}}
  end

  def unsubscribe(%User{} = user, %{"id" => id}) do
    with {:ok, id} <- device_id(id) do
      {removed, _} =
        Repo.delete_all(from(s in Subscription, where: s.user_id == ^user.id and s.id == ^id))

      {:ok, %{"removed" => removed > 0}}
    end
  end

  def unsubscribe(%User{}, _params),
    do:
      {:error,
       Error.new(:invalid_params, %{
         field: "endpoint",
         reason: "is a string, or give the browser's id instead"
       })}

  defp device_id(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> {:ok, id}
      :error -> refused("id", "is a browser's id, as me.push lists it")
    end
  end

  defp device_id(_id), do: refused("id", "is a browser's id, as me.push lists it")

  # What a person calls a browser: one line of at most `@name_bytes`; empty is no name.
  defp name(nil), do: {:ok, nil}

  defp name(name) when is_binary(name) do
    name = String.trim(name)

    cond do
      name == "" -> {:ok, nil}
      byte_size(name) > @name_bytes -> refused("name", "is at most #{@name_bytes} bytes")
      String.contains?(name, ["\n", "\r"]) -> refused("name", "is one line")
      true -> {:ok, name}
    end
  end

  defp name(_name), do: refused("name", "is text, or null for none")

  @doc "Whether a browser of the person's takes Web Push: push is on, and one is subscribed."
  @impl Troupe.Plane.Notifications.Channel
  def reaches?(subject) do
    enabled?() and Repo.exists?(subscriptions(subject))
  end

  @doc """
  One attempt at telling the browsers of the person `subject` of `event`: each of them
  once, and the answer as `Troupe.Plane.Notifications.Channel` reads it. A subscription
  whose push service says it is gone is removed.
  """
  @impl Troupe.Plane.Notifications.Channel
  def deliver(subject, _instance, event) do
    if enabled?() do
      payload = Jason.encode!(payload(event))

      subject
      |> subscriptions()
      |> Repo.all()
      |> Enum.map(&send_one(&1, payload))
      |> outcome()
    else
      {:error, "Web Push is switched off on this plane"}
    end
  end

  defp subscriptions(subject) do
    from(s in Subscription,
      join: u in User,
      on: u.id == s.user_id,
      where: u.subject == ^subject
    )
  end

  # Told where one browser took it; gone where every one is; else a retry where one may
  # yet take it, and the refusal where none ever will.
  defp outcome([]), do: {:error, :gone}

  defp outcome(results) do
    cond do
      :ok in results -> :ok
      Enum.all?(results, &(&1 == :gone)) -> {:error, :gone}
      retry = Enum.find(results, &match?({:retry, _}, &1)) -> {:error, retry}
      true -> {:error, results |> Enum.find(&match?({:refused, _}, &1)) |> elem(1)}
    end
  end

  # -- what is sent -------------------------------------------------------------------

  # A run's ending as `trigger.run_ended` says it; a session's event as the fixed payload.
  defp payload(%{"run" => ended}) when is_map(ended), do: cut_reasons(ended, @told)
  defp payload(event), do: cut_reasons(event, @event)

  defp cut_reasons(map, keys) do
    map
    |> Map.take(keys)
    |> Map.new(fn
      {key, reason} when key in ~w(done_reason failed_reason reason) and is_binary(reason) ->
        {key, cut(reason)}

      pair ->
        pair
    end)
  end

  defp cut(text) when byte_size(text) <= @reason_bytes, do: text
  defp cut(text), do: String.slice(text, 0, @reason_bytes - 3) <> "..."

  defp send_one(%Subscription{} = subscription, payload) do
    host = URI.parse(subscription.endpoint).host

    with {:ok, keys} <- browser_keys(subscription),
         {:ok, body} <- Message.encrypt(payload, keys),
         {:ok, authorization} <- Key.authorization(subscription.endpoint),
         {:ok, response} <- Notify.request(subscription.endpoint, request(body, authorization)) do
      case response.status do
        status when status in 200..299 ->
          :ok

        status when status in [404, 410] ->
          # Gone at the browser's end: it unsubscribed, or its person cleared the site.
          Repo.delete(subscription, allow_stale: true)
          :gone

        status when status == 429 or status >= 500 ->
          {:retry, "the push service at #{host} answered #{status}"}

        status ->
          Logger.warning("troupe plane: the push service at #{host} answered #{status}")
          {:refused, "the push service at #{host} answered #{status}"}
      end
    else
      {:error, reason} when is_binary(reason) ->
        # The egress checks at send, or the push service not answering: either may say
        # otherwise at the next attempt.
        {:retry, "no push to #{host}: #{reason}"}

      {:error, reason} ->
        Logger.warning("troupe plane: no push to #{host}: #{inspect(reason)}")
        {:refused, "no push to #{host}: #{inspect(reason)}"}
    end
  end

  defp request(body, authorization) do
    [
      method: :post,
      body: body,
      headers: [
        {"authorization", authorization},
        {"content-encoding", "aes128gcm"},
        {"content-type", "application/octet-stream"},
        {"ttl", Integer.to_string(@ttl_seconds)},
        {"urgency", "normal"}
      ]
    ]
  end

  defp browser_keys(%Subscription{p256dh: p256dh, auth: auth}) do
    with {:ok, p256dh} <- decode(p256dh), {:ok, auth} <- decode(auth) do
      {:ok, %{p256dh: p256dh, auth: auth}}
    end
  end

  # -- what is kept -------------------------------------------------------------------

  defp switched_on do
    if enabled?(),
      do: :ok,
      else: {:error, Error.new(:forbidden, %{reason: "Web Push is switched off on this plane"})}
  end

  # A push service's address: https, at most 2 KiB, and a target the plane may send to by
  # what it says, before DNS is asked; send asks again.
  defp endpoint(endpoint) when is_binary(endpoint) and byte_size(endpoint) <= 2048 do
    with %URI{scheme: "https"} <- URI.parse(endpoint),
         :ok <- Notify.validate(endpoint) do
      {:ok, endpoint}
    else
      %URI{} -> refused("endpoint", "is an https URL")
      {:error, reason} -> refused("endpoint", reason)
    end
  end

  defp endpoint(_endpoint), do: refused("endpoint", "is an https URL of at most 2048 bytes")

  defp keys(%{"p256dh" => p256dh, "auth" => auth}) when is_binary(p256dh) and is_binary(auth) do
    case {decode(p256dh), decode(auth)} do
      {{:ok, point}, {:ok, secret}} ->
        cond do
          not Message.public_key?(point) -> refused("keys.p256dh", "is a P-256 public key")
          byte_size(secret) != 16 -> refused("keys.auth", "is 16 bytes")
          true -> {:ok, p256dh, auth}
        end

      _undecoded ->
        refused("keys", "are base64url")
    end
  end

  defp keys(_keys), do: refused("keys", "are {p256dh, auth}")

  defp refused(field, reason),
    do: {:error, Error.new(:invalid_params, %{field: field, reason: reason})}

  # Base64url as a browser writes it, with or without padding.
  defp decode(text) do
    case Base.url_decode64(text, padding: false) do
      {:ok, bytes} -> {:ok, bytes}
      :error -> with :error <- Base.url_decode64(text), do: {:error, "is not base64url"}
    end
  end

  # The newest `@most` of a person's browsers are kept: a browser that stopped answering
  # without saying so would otherwise be sent to for ever.
  defp prune(%User{id: user_id}) do
    keep =
      from(s in Subscription,
        where: s.user_id == ^user_id,
        order_by: [desc: s.updated_at],
        limit: @most,
        select: s.id
      )

    Repo.delete_all(
      from(s in Subscription, where: s.user_id == ^user_id and s.id not in subquery(keep))
    )
  end
end
