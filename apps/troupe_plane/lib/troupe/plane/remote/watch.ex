defmodule Troupe.Plane.Remote.Watch do
  @moduledoc """
  A person's watch on the laptop sessions offered to them: `GET /v1/relay/watch`.

  The desktop app and the console list what `remote.list` answers, and a list that is
  asked every few seconds is a poll. This socket is what they hold instead, one per
  signed-in client: it takes the person's ordinary plane token (the one `/rpc` takes) at
  `initialize`, answers with the person's whole list as `remote.list` would (`sessions`),
  and then sends `remote.changed {sessions}`, the whole list again, each time it changes:
  an offer made, shared anew or withdrawn, a laptop come or gone. A change elsewhere is
  never sent:
  the plane tells a watch only of changes that name its person
  (`Troupe.Plane.Remote.changed/1`), and the watch sends a list only where it differs from
  the last one it sent.

  The invitations to the person ride the same socket (#765): the answer carries them as
  `invites.list` would (`invites`), and `invites.changed {invites}`, the whole list again,
  follows each invitation to them made, changed or taken back
  (`Troupe.Plane.Invites.changed/1`). A client that does not know the notification ignores
  it. A private session's invitation says whether it is offered now (`offered`), so a change
  to its offer is told as both: the laptop's list and the invitations, each where it moved.
  An artifact shared with the person by name is told as `artifacts.changed {shared: {id,
  title, role, by}}`, once, as it happens (`Troupe.Plane.Artifacts.People.told/3`): the
  gallery asks `artifact.list` again. The watch is the `app` channel's way to the person
  (`Troupe.Plane.Notifications.App`): it joins its person's group at `initialize`, and each
  delivery handed to it is acknowledged as it is taken and written as a frame. A run of a
  trigger that names the person in `notify` and asks for it (`notify_on_end`) is told as
  `trigger.run_ended`; a pod session of theirs that waits for them, ends a turn or stops a
  loop as `notifications.event`, the plane's fixed payload; each once, as it happens, unless
  the person turned that off for themselves (`Troupe.Plane.Notifications`). A change to what
  they chose to be told is `notifications.changed`, the whole of it as `me.notifications`
  answers. Platform news
  that was written, changed or retired, or that the person put away in another client, is
  `news.changed`, what shows to them now as `me.news` answers.

  It carries nothing of a session, and asks nothing of a laptop: what it sends is the
  listing's metadata. It is renewed on the open socket (`auth.refresh`), warned two
  minutes before its token ends (`auth.expiring`), and closed with `auth.expired` after.
  A person deactivated is closed at the next change.
  """

  @behaviour WebSock

  alias Troupe.Plane.Artifacts.People
  alias Troupe.Plane.{Identity, Invites, News, Notifications, Remote}
  alias Troupe.Plane.Identity.User
  alias Troupe.Plane.Notifications.App
  alias Troupe.Plane.Remote.Auth
  alias Troupe.Protocol.{Error, JSONRPC}

  @renew_warning_seconds 120
  @expiry_grace_seconds 30

  @impl WebSock
  def init(opts) do
    {:ok,
     %{
       bearer: Keyword.get(opts, :bearer),
       user: nil,
       sent: nil,
       invites: nil,
       timers: [],
       expires_at: nil
     }}
  end

  @impl WebSock
  def handle_in({text, [opcode: :text]}, state) do
    case JSONRPC.decode(text) do
      {:ok, message} -> handle_message(message, state)
      {:error, error} -> {:push, frame({:error, nil, error}), state}
    end
  end

  def handle_in({_data, [opcode: _other]}, state), do: {:stop, :normal, 1003, state}

  defp handle_message({:request, id, "initialize", params}, %{user: nil} = state) do
    with {:ok, user, claims} <- Auth.person(get_in(params, ["auth", "token"]) || state.bearer),
         :ok <- Remote.subscribe(),
         :ok <- Invites.subscribe(),
         :ok <- People.subscribe(),
         :ok <- Notifications.subscribe(),
         :ok <- News.subscribe(),
         :ok <- App.watching(user.subject) do
      rows = Remote.rows(user)
      invites = Invites.to(user)
      state = expiry(%{state | user: user, sent: rows, invites: invites}, claims["exp"])

      # The list as it stands is in the answer, and only a change follows it: a list sent
      # in the same breath as the answer can wait in a client's buffer for its next read.
      result = %{
        "protocol_version" => Troupe.Protocol.version(),
        "server_info" => %{"name" => "troupe-plane", "watch" => "remote"},
        "principal" => %{"subject" => user.subject, "display_name" => user.display_name},
        "scopes" => [],
        "capabilities" => %{
          "remote_changed" => true,
          "invites_changed" => true,
          "artifacts_changed" => true,
          "trigger_run_ended" => true,
          "notifications_changed" => true,
          "notifications_event" => true,
          "news_changed" => true
        },
        "auth" => %{"expires_at" => claims["exp"]},
        "sessions" => rows,
        "invites" => invites
      }

      {:push, frame({:result, id, result}), state}
    else
      {:error, %Error{} = error} -> refuse(id, error, state)
      {:error, reason} -> refuse(id, Error.new(:unavailable, %{reason: inspect(reason)}), state)
    end
  end

  defp handle_message({:request, id, _method, _params}, %{user: nil} = state) do
    refuse(id, Error.new(:not_initialized), state)
  end

  defp handle_message({:request, id, "auth.refresh", params}, state) do
    with {:ok, user, claims} <- Auth.person(get_in(params, ["auth", "token"])),
         true <- user.subject == state.user.subject do
      state = expiry(%{state | user: user}, claims["exp"])
      {:push, frame({:result, id, %{"auth" => %{"expires_at" => claims["exp"]}}}), state}
    else
      _refused ->
        refuse(id, Error.new(:unauthenticated, %{reason: "not this watch's person"}), state)
    end
  end

  # The list again, for a client that wants to be sure rather than wait for a change.
  defp handle_message({:request, id, "remote.list", _params}, state) do
    rows = Remote.rows(state.user)
    {:push, frame({:result, id, %{"sessions" => rows}}), %{state | sent: rows}}
  end

  defp handle_message({:request, id, "invites.list", _params}, state) do
    invites = Invites.to(state.user)
    {:push, frame({:result, id, %{"invites" => invites}}), %{state | invites: invites}}
  end

  defp handle_message({:request, id, method, _params}, state) do
    {:push, frame({:error, id, Error.new(:method_not_found, %{method: method})}), state}
  end

  defp handle_message(_notification_or_answer, state), do: {:ok, state}

  @impl WebSock
  def handle_info({changed, subjects}, %{user: %User{subject: subject}} = state)
      when changed in [:remote_changed, :invites_changed] do
    if subject in subjects, do: tell(Identity.get_user(subject), state), else: {:ok, state}
  end

  # An artifact shared with the person by name: told once, as it happened.
  def handle_info({:artifact_shared, subject, shared}, %{user: %User{subject: subject}} = state),
    do: {:push, frame({:notification, "artifacts.changed", %{"shared" => shared}}), state}

  # A delivery on the `app` channel, handed only to the watches of its person: acknowledged
  # as it is taken, and written once.
  def handle_info({:notification_event, event, reply}, %{user: %User{}} = state) do
    {method, params} = App.take(event, reply)
    {:push, frame({:notification, method, params}), state}
  end

  # What the person chose to be told changed, in whichever client: the whole of it again.
  def handle_info(
        {:notifications_changed, subject, chosen},
        %{user: %User{subject: subject}} = state
      ),
      do: {:push, frame({:notification, "notifications.changed", chosen}), state}

  # The news changed for everybody, or this person put a message away in another client:
  # what shows to them now, the whole of it again.
  def handle_info({:news_changed, to}, %{user: %User{subject: subject} = user} = state)
      when to == :everyone or to == subject,
      do: {:push, frame({:notification, "news.changed", News.of(user)}), state}

  def handle_info({:news_changed, _somebody_else}, state), do: {:ok, state}

  def handle_info(:auth_expiring, state) do
    {:push, frame({:notification, "auth.expiring", %{"expires_at" => state.expires_at}}), state}
  end

  def handle_info(:auth_expired, state) do
    {:stop, :normal, 1000, [frame({:notification, "auth.expired", %{}})], state}
  end

  def handle_info(_message, state), do: {:ok, state}

  # A change that names the person: their list and their invitations again, each where it
  # moved, or the end of the watch for a person no longer active.
  defp tell(%User{active: true} = user, state) do
    {listed, state} = list(%{state | user: user})
    {invited, state} = invitations(state)

    case listed ++ invited do
      [] -> {:ok, state}
      changed -> {:push, changed, state}
    end
  end

  defp tell(_gone, state) do
    {:stop, :normal, 1000,
     [frame({:notification, "auth.expired", %{"reason" => "account deactivated"}})], state}
  end

  # The invitations to the person, as a frame where they differ from the last ones sent.
  defp invitations(state) do
    invites = Invites.to(state.user)

    if invites == state.invites,
      do: {[], state},
      else:
        {[frame({:notification, "invites.changed", %{"invites" => invites}})],
         %{state | invites: invites}}
  end

  # The person's list, as a frame where it differs from the last one sent.
  defp list(state) do
    rows = Remote.rows(state.user)

    if rows == state.sent,
      do: {[], state},
      else:
        {[frame({:notification, "remote.changed", %{"sessions" => rows}})], %{state | sent: rows}}
  end

  defp refuse(id, error, state), do: {:stop, :normal, 1000, [frame({:error, id, error})], state}

  defp expiry(state, exp) when is_integer(exp) do
    Enum.each(state.timers, &Process.cancel_timer/1)
    now = System.system_time(:second)
    warn = max((exp - @renew_warning_seconds - now) * 1000, 0)
    hard = max((exp + @expiry_grace_seconds - now) * 1000, 0)

    %{
      state
      | expires_at: exp,
        timers: [
          Process.send_after(self(), :auth_expiring, warn),
          Process.send_after(self(), :auth_expired, hard)
        ]
    }
  end

  defp expiry(state, _exp), do: state

  defp frame(message), do: {:text, JSONRPC.encode(message)}
end
