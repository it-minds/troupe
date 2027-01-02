defmodule Troupe.Plane.Notifications.Webhook do
  @moduledoc """
  The webhook channel (#1346): each instance an administrator configured
  (`Troupe.Plane.Notifications.Instances`) is a URL the plane posts a person's
  notifications to, in its template's shape. One implementation for every chat tool: Teams,
  Slack and Rocket.Chat differ by URL and preset, and a relay or any other system takes the
  plain event, so nothing here knows which tool is at the other end.

  ## A post

  `POST` to the instance's URL, held to everything a trigger's `notify_url` is
  (`Troupe.Plane.Triggers.Notify.request/2`: the URL checks again at send, to the address
  they passed, no redirect followed), with ten seconds for an answer. The body is the
  instance's template filled from the event (`Troupe.Plane.Notifications.Template`), and it
  carries the Standard Webhooks headers over the bytes sent: `webhook-id`, the same for one
  event and person across retries and different for each person; `webhook-timestamp`; and
  `webhook-signature`, `v1,` and the base64 HMAC-SHA256 of `id.timestamp.body` under the
  instance's key in transit. A chat tool ignores them and a relay checks them.

  ## What an answer means

  * 2xx: told.
  * 5xx, no answer in time, or a refusal at send (DNS may answer otherwise next time): a
    retry, which the plane makes after its backoff.
  * 429: a retry after what `Retry-After` asks, in seconds, where that is longer than the
    backoff.
  * 404 or 410: a retry, and where every attempt answered so the instance is `gone`
    (`gone/2`): nothing more is tried on it until it is given a new URL.
  * Anything else, or a template or a key that cannot be used: not told, with the reason,
    at once.
  """

  @behaviour Troupe.Plane.Notifications.Channel

  alias Troupe.Plane.Identity
  alias Troupe.Plane.Identity.User
  alias Troupe.Plane.Notifications.{Instance, Instances, Template}
  alias Troupe.Plane.{Repo, TransitHmac}
  alias Troupe.Plane.Sessions.Session
  alias Troupe.Plane.Triggers.Notify

  @timeout_ms 10_000
  # The longest a 429's `Retry-After` holds a delivery: the backoff is the plane's, and a
  # far end asking for an hour is answered by the attempts running out instead.
  @retry_after_most_ms 300_000

  @impl true
  def reaches?(_subject), do: true

  @impl true
  def deliver(subject, name, event) do
    with {:ok, instance} <- usable(Instances.get(name), name),
         {:ok, body} <- body(instance, event, Identity.get_user(subject)) do
      instance
      |> send_signed(message_id(event["id"], subject), body)
      |> answered(instance)
    end
  end

  @impl true
  def gone(name, reason), do: Instances.mark_gone(name, reason)

  defp usable(nil, name), do: {:error, "the channel #{name} was removed"}
  defp usable(%Instance{state: "gone"}, _name), do: {:error, :gone}

  defp usable(%Instance{url: nil, name: name}, _name),
    do: {:error, "the channel #{name} has no URL yet"}

  defp usable(%Instance{} = instance, _name), do: {:ok, instance}

  defp body(instance, event, user) do
    values =
      Template.values(
        event,
        person(user),
        user && Instances.handle(user.id, instance.name),
        session_title(event["session_id"])
      )

    case Template.render(
           Instances.template(instance, values["handle"]),
           values,
           Instances.escape(instance)
         ) do
      {:ok, body} -> {:ok, body}
      {:error, reason} -> {:error, "the channel's template: #{reason}"}
    end
  end

  @doc "What `{{person}}` says of a person: their display name, else their e-mail."
  @spec person(User.t() | nil) :: String.t() | nil
  def person(%User{display_name: name}) when is_binary(name) and name != "", do: name
  def person(%User{email: email}) when is_binary(email), do: email
  def person(_user), do: nil

  defp session_title(id) when is_binary(id) do
    case Repo.get(Session, id) do
      %Session{title: title} when is_binary(title) and title != "" -> title
      _none -> nil
    end
  end

  defp session_title(_id), do: nil

  # The same for one occurrence and person, whichever attempt, and different for each
  # person told of it on one instance, so a relay that drops a `webhook-id` it has seen
  # drops a retry and never a second person. Names nobody.
  defp message_id(occurrence, subject) do
    digest = :crypto.hash(:sha256, "#{occurrence}\n#{subject}")
    "msg_" <> (digest |> Base.encode16(case: :lower) |> binary_part(0, 32))
  end

  @doc """
  Post `body` to the instance's URL, signed with its key under `id`: the response,
  whatever its status, or why there was none.
  """
  @spec send_signed(Instance.t(), String.t(), String.t()) ::
          {:ok, Req.Response.t()} | {:error, term()}
  def send_signed(%Instance{} = instance, id, body) do
    timestamp = Integer.to_string(System.system_time(:second))

    case TransitHmac.hmac(Instances.transit_name(instance), "#{id}.#{timestamp}.#{body}") do
      {:ok, mac} ->
        Notify.request(instance.url,
          method: :post,
          body: body,
          receive_timeout: @timeout_ms,
          headers: [
            {"content-type", "application/json"},
            {"webhook-id", id},
            {"webhook-timestamp", timestamp},
            {"webhook-signature", "v1," <> Base.encode64(mac)}
          ]
        )

      {:error, :no_secret} ->
        {:error, :no_key}

      {:error, reason} ->
        {:error, {:transit, reason}}
    end
  end

  @doc """
  One post to the instance's URL and no retry (#1682): `:ok`, or the word its audit takes
  (`status_<n>`, `no_answer`) and the reason in words. A 404 or 410 here marks nothing
  gone: the attempts of a delivery decide that.
  """
  @spec post_once(Instance.t(), String.t(), String.t()) :: :ok | {:error, String.t(), String.t()}
  def post_once(%Instance{} = instance, id, body) do
    response = send_signed(instance, id, body)

    case answered(response, instance) do
      :ok -> :ok
      {:error, failure} -> {:error, audit_word(response), reason(failure)}
    end
  end

  defp audit_word({:ok, %Req.Response{status: status}}), do: "status_#{status}"
  defp audit_word(_no_response), do: "no_answer"

  defp answered({:ok, %Req.Response{status: status}}, _instance) when status in 200..299,
    do: :ok

  defp answered({:ok, %Req.Response{status: 429} = response}, instance),
    do:
      {:error,
       {:retry, "#{Instances.host(instance.url)} answered 429", after_ms: retry_after(response)}}

  defp answered({:ok, %Req.Response{status: status}}, instance) when status in [404, 410],
    do: {:error, {:retry, "#{Instances.host(instance.url)} answered #{status}", gone: true}}

  defp answered({:ok, %Req.Response{status: status}}, instance) when status >= 500,
    do: {:error, {:retry, "#{Instances.host(instance.url)} answered #{status}"}}

  defp answered({:ok, %Req.Response{status: status}}, instance),
    do: {:error, "#{Instances.host(instance.url)} answered #{status}"}

  defp answered({:error, :no_key}, instance),
    do:
      {:error,
       "the channel #{instance.name} has no signing key in OpenBao: rotate it with admin.notification.channel.key.rotate"}

  defp answered({:error, {:transit, reason}}, _instance),
    do: {:error, {:retry, "OpenBao did not sign it: #{inspect(reason)}"}}

  defp answered({:error, reason}, instance),
    do: {:error, {:retry, "no post to #{Instances.host(instance.url)}: #{said(reason)}"}}

  defp said(reason) when is_binary(reason), do: reason
  defp said(reason), do: inspect(reason)

  # Seconds, as a far end writes it; a date, or anything else, asks for nothing more than
  # the backoff.
  defp retry_after(response) do
    with [value | _] <- Req.Response.get_header(response, "retry-after"),
         {seconds, ""} when seconds >= 0 <- Integer.parse(String.trim(value)) do
      min(seconds * 1_000, @retry_after_most_ms)
    else
      _no_seconds -> 0
    end
  end

  # -- a preview and a test ---------------------------------------------------------------

  @doc """
  What a template makes of the sample event (`Template.sample/3`) for `person` and
  `handle`, of the team `team`, its values escaped as `escape` says: the body, or why there is none.
  """
  @spec preview(
          String.t(),
          String.t() | nil,
          String.t() | nil,
          String.t() | nil,
          String.t() | nil
        ) ::
          {:ok, String.t()} | {:error, String.t()}
  def preview(template, team, person, handle, escape \\ nil),
    do: Template.render(template, Template.sample(team, person, handle), escape)

  @doc """
  Send the sample event to `instance` once, now, for `person` with `handle`: the body sent,
  and whether it was taken, with the status or the reason. Never retried and never
  recorded: a test says what happened at once.
  """
  @spec test(Instance.t(), String.t() | nil, String.t() | nil) :: map()
  def test(%Instance{} = instance, person, handle) do
    team = instance.team && instance.team.name

    with {:ok, instance} <- usable(instance, instance.name),
         {:ok, body} <-
           preview(
             Instances.template(instance, handle),
             team,
             person,
             handle,
             Instances.escape(instance)
           ) do
      id = "msg_test_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

      case instance |> send_signed(id, body) |> answered(instance) do
        :ok ->
          %{"preview" => body, "delivered" => true, "reason" => nil}

        {:error, failure} ->
          %{"preview" => body, "delivered" => false, "reason" => reason(failure)}
      end
    else
      {:error, :gone} ->
        %{
          "preview" => nil,
          "delivered" => false,
          "reason" => "the channel is gone (#{instance.gone_reason}): give it a new URL"
        }

      {:error, reason} ->
        %{"preview" => nil, "delivered" => false, "reason" => reason}
    end
  end

  defp reason({:retry, reason}), do: reason
  defp reason({:retry, reason, _opts}), do: reason
  defp reason(reason), do: said(reason)
end
