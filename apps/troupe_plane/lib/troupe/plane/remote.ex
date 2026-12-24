defmodule Troupe.Plane.Remote do
  @moduledoc """
  Laptop sessions offered to the plane for steering from another device (#58).

  A laptop's daemon dials `/v1/relay` with its person's plane token and offers sessions
  over it (`Troupe.Plane.Remote.Laptop`); a person it shared one with, or its owner on
  another device, asks `/rpc` for `remote.list` and `remote.open` and attaches at
  `/v1/relay/session` with the token that answers (`Troupe.Plane.Remote.Viewer`). The
  plane relays protocol messages between the two, checks each against
  `Troupe.Protocol.Relay` on the way, and keeps nothing of them: the row here is who
  offered what to whom and whether the laptop is there.

  **Online is a live connection.** Each session a laptop's connection offers is a
  `:global` name held by that connection's process, so any replica finds the laptop, and
  a connection that dies takes its names with it. A row with no name is offline, since
  `offline_since`; nobody is queued to it.

  **The laptop decides.** The plane holds a person to what the row says, and the laptop
  holds them again to its own record: a share the plane invented reaches nobody.

  **The laptop keeps its own sign-in while it offers** (slice 2). At its first offer the
  daemon asks `remote.grant` with the token its person's client handed it, and keeps the
  answer, a grant for that person and device, in its operating system's credential
  store. It exchanges the grant at `/auth/relay` for a token that opens the laptop's door
  and nothing else, so the offer stays up after the client that made it has closed or its
  token has lapsed. Withdrawing the last offer, signing out or `troupe logout` releases
  it (`/auth/relay/release`). Both are in the audit trail, as `remote.grant` and
  `remote.release`, with the device.

  **A team's administrators may forbid offering** (`teams.remote_offering_allowed`): a
  person in a team that does not allow it is refused a grant, an offer and an attach to
  one they made earlier, with the team named.

  **A private session, offered with its owner's consent** (#765). The laptop says so
  (`private`), and so does the plane's own row of the session where it has one. While it is
  offered the relay carries it unsealed, as it carries any offered session, and keeps none
  of it; a person the offer names steers it only while they also hold an invitation into it
  with `control` (`Troupe.Plane.Invites`), so taking the invitation back ends their
  steering at once wherever the laptop's record stands. The offer is in the audit trail as
  `remote.offer` with `private: true`.
  """

  import Ecto.Query

  alias Troupe.Plane.{Audit, Identity, Invites, Sessions, Tokens}
  alias Troupe.Plane.Identity.User
  alias Troupe.Plane.Remote.{Grant, Offer}
  alias Troupe.Plane.Repo
  alias Troupe.Protocol.{Error, Relay, SessionId}

  @audience "troupe-relay"
  @laptop_audience "troupe-relay-laptop"
  # A grant nobody has exchanged for this long is refused: a laptop away that long signs
  # in again at its next offer.
  @grant_idle_days 30

  @doc "The audience of a token for a relayed session, which no pod and no plane call takes."
  @spec audience() :: String.t()
  def audience, do: @audience

  @doc """
  The audience of the token a daemon's own grant is exchanged for: the laptop's door,
  `/v1/relay`, and nothing else, neither `/rpc` nor a pod nor a viewer's door.
  """
  @spec laptop_audience() :: String.t()
  def laptop_audience, do: @laptop_audience

  # -- the team's switch --------------------------------------------------------

  # `:ok` where `user` may offer a laptop session, and `forbidden` naming the team where a
  # team they are in does not allow it. The strictest of a person's teams holds.
  @spec offering_allowed(User.t()) :: :ok | {:error, Error.t()}
  defp offering_allowed(%User{} = user) do
    case Enum.find(Identity.teams_for(user), &(&1.remote_offering_allowed == false)) do
      nil ->
        :ok

      team ->
        {:error,
         Error.new(:forbidden, %{
           team: team.name,
           reason:
             "#{team.name}'s administrators do not allow offering a laptop session " <>
               "for steering from another device"
         })}
    end
  end

  # -- the laptop's own sign-in -------------------------------------------------

  @doc """
  A grant for `user`'s daemon on `device`, asked with the person's own plane token at the
  daemon's first offer. One per person and device: a new one replaces the last. Answers
  the grant, `rg_<id>.<secret>`, which the plane keeps only the hash of.
  """
  @spec grant(User.t(), String.t() | nil) :: {:ok, map()} | {:error, Error.t()}
  def grant(%User{} = user, device) do
    with {:ok, device} <- device(device),
         :ok <- offering_allowed(user) do
      secret = 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

      Repo.delete_all(from(g in Grant, where: g.subject == ^user.subject and g.device == ^device))

      attrs = %{subject: user.subject, device: device, secret_hash: hash(secret)}

      case %Grant{} |> Grant.changeset(attrs) |> Repo.insert() do
        {:ok, grant} ->
          {:ok, _} = Audit.record(user.subject, "remote.grant", device, %{"device" => device})
          {:ok, %{"grant" => "rg_#{grant.id}.#{secret}", "device" => device}}

        {:error, changeset} ->
          {:error, Error.new(:invalid_params, %{reason: inspect(changeset.errors)})}
      end
    end
  end

  @doc """
  A grant exchanged for a token of the laptop's door, for fifteen minutes, naming the
  person and the device. `unauthenticated` for a grant the plane does not hold, one
  released, one idle too long, or a person no longer active.
  """
  @spec redeem(String.t() | nil) :: {:ok, map()} | {:error, Error.t()}
  def redeem(presented) do
    with {:ok, grant} <- find_grant(presented),
         :ok <- not_idle(grant),
         %User{active: true} = user <- Identity.get_user(grant.subject),
         :ok <- offering_allowed(user) do
      claims = %{
        "sub" => user.subject,
        "name" => user.display_name,
        "email" => user.email,
        "device" => grant.device,
        "via" => "daemon",
        "scopes" => []
      }

      case Tokens.mint(claims, audience: @laptop_audience) do
        {:ok, token, payload} ->
          grant |> Ecto.Changeset.change(used_at: DateTime.utc_now()) |> Repo.update!()

          {:ok,
           %{
             "token" => token,
             "expires_at" => payload["exp"],
             "subject" => user.subject,
             "device" => grant.device
           }}

        {:error, reason} ->
          {:error, Error.new(:unavailable, %{reason: "no token could be minted: #{inspect(reason)}"})}
      end
    else
      %User{} -> {:error, Error.new(:forbidden, %{reason: "account deactivated"})}
      nil -> {:error, Error.new(:unauthenticated, %{reason: "no such user"})}
      {:error, %Error{} = error} -> {:error, error}
    end
  end

  @doc """
  The daemon lets its grant go: the last offer withdrawn, its person signed out. Gone from
  the plane, and the laptop's connection, if it is open, carries on until its token ends.
  `:ok` for one the plane does not hold too, since there is nothing left to release.
  """
  @spec release(String.t() | nil) :: :ok
  def release(presented) do
    case find_grant(presented) do
      {:ok, grant} ->
        Repo.delete!(grant)

        {:ok, _} =
          Audit.record(grant.subject, "remote.release", grant.device, %{"device" => grant.device})

        :ok

      {:error, _unknown} ->
        :ok
    end
  end

  defp find_grant("rg_" <> rest) do
    with [id, secret] <- String.split(rest, ".", parts: 2),
         {:ok, id} <- Ecto.UUID.cast(id),
         %Grant{} = grant <- Repo.get(Grant, id),
         presented = hash(secret),
         true <- :crypto.hash_equals(presented, grant.secret_hash) do
      {:ok, grant}
    else
      _ -> {:error, Error.new(:unauthenticated, %{reason: "not a grant this plane holds"})}
    end
  end

  defp find_grant(_presented),
    do: {:error, Error.new(:unauthenticated, %{reason: "not a grant this plane holds"})}

  defp not_idle(%Grant{used_at: used, inserted_at: made}) do
    last = used || made

    if DateTime.diff(DateTime.utc_now(), last, :day) < @grant_idle_days,
      do: :ok,
      else: {:error, Error.new(:unauthenticated, %{reason: "the grant was not used for #{@grant_idle_days} days"})}
  end

  defp hash(secret), do: :crypto.hash(:sha256, secret)

  defp device(device) when is_binary(device) and byte_size(device) in 1..128, do: {:ok, device}

  defp device(_device),
    do: {:error, Error.new(:invalid_params, %{field: "device", reason: "a laptop names its device"})}

  @doc "The `:global` name the connection offering `session_id` holds."
  @spec name(String.t()) :: term()
  def name(session_id), do: {__MODULE__, :session, session_id}

  @doc "The process of the laptop connection offering the session now, or `nil`."
  @spec laptop(String.t()) :: pid() | nil
  def laptop(session_id) do
    case :global.whereis_name(name(session_id)) do
      :undefined -> nil
      pid -> pid
    end
  end

  # -- offering ---------------------------------------------------------------

  @doc """
  Record one offer from `user`'s laptop `device`: the session, its workspace's name and
  the share, each `%{"person" => subject or email, "role" => "observe" | "control"}`, and
  `private` for a private session its owner consented to offer. Answers the share as
  resolved. A session another person offered is a `conflict`.
  """
  @spec offer(User.t(), String.t(), map()) :: {:ok, Offer.t()} | {:error, Error.t()}
  def offer(%User{} = user, device, params) do
    with :ok <- offering_allowed(user),
         {:ok, session_id} <- session_id(params["session_id"]),
         {:ok, people} <- resolve(params["share"], user),
         :ok <- not_anothers(session_id, user) do
      now = DateTime.utc_now()

      attrs = %{
        session_id: session_id,
        owner_subject: user.subject,
        device: device,
        workspace: label(params["workspace"]),
        shares: %{"people" => people},
        offered_at: now,
        offline_since: nil,
        paused_reason: nil,
        private: private?(session_id, params)
      }

      existing = Repo.get(Offer, session_id) || %Offer{}

      case existing |> Offer.changeset(attrs) |> Repo.insert_or_update() do
        {:ok, offer} -> {:ok, offer}
        {:error, changeset} -> {:error, Error.new(:invalid_params, %{reason: inspect(changeset.errors)})}
      end
    end
  end

  @doc """
  The laptop's whole record, as it connects: each offer recorded, and every other row of
  this person's from this device dropped, since the laptop no longer offers it. Answers
  the offers kept and the refusals, by session.
  """
  @spec sync(User.t(), String.t(), list()) :: {[Offer.t()], [{String.t(), Error.t()}]}
  def sync(%User{} = user, device, offers) when is_list(offers) do
    results = Enum.map(offers, &{&1["session_id"], offer(user, device, &1)})
    kept = for {_id, {:ok, offer}} <- results, do: offer
    refused = for {id, {:error, error}} <- results, do: {id, error}
    kept_ids = Enum.map(kept, & &1.session_id)

    Repo.delete_all(
      from(o in Offer,
        where: o.owner_subject == ^user.subject and o.device == ^device and o.session_id not in ^kept_ids
      )
    )

    {kept, refused}
  end

  @doc "Withdraw one of the person's own offers."
  @spec withdraw(User.t(), String.t()) :: :ok
  def withdraw(%User{} = user, session_id) do
    Repo.delete_all(
      from(o in Offer, where: o.session_id == ^session_id and o.owner_subject == ^user.subject)
    )

    :ok
  end

  @doc """
  The laptop's connection went: what it offered is offline from now, paused for `reason`
  (`Troupe.Protocol.Relay.paused_reasons/0`).
  """
  @spec offline(String.t(), String.t(), [String.t()], String.t()) :: :ok
  def offline(subject, device, session_ids, reason \\ "offline") do
    now = DateTime.utc_now()

    Repo.update_all(
      from(o in Offer,
        where:
          o.owner_subject == ^subject and o.device == ^device and o.session_id in ^session_ids and
            is_nil(o.offline_since)
      ),
      set: [offline_since: now, paused_reason: reason]
    )

    :ok
  end

  # -- seeing -----------------------------------------------------------------

  @doc "The offers `user` may see: their own and those shared with them."
  @spec visible(User.t()) :: [{Offer.t(), String.t()}]
  def visible(%User{} = user) do
    Offer
    |> order_by([o], desc: o.offered_at)
    |> Repo.all()
    |> Enum.flat_map(fn offer ->
      case role(offer, user) do
        nil -> []
        role -> [{offer, role}]
      end
    end)
  end

  @doc """
  The offer and the role `user` holds on it: `control` for its owner, the share's for
  somebody it names, `not_found` for anybody else, as for a session nobody showed them.
  """
  @spec access(String.t() | nil, User.t()) :: {:ok, Offer.t(), String.t()} | {:error, Error.t()}
  def access(session_id, %User{} = user) when is_binary(session_id) do
    with %Offer{} = offer <- Repo.get(Offer, session_id),
         role when is_binary(role) <- role(offer, user),
         :ok <- owner_allowed(offer) do
      {:ok, offer, role}
    else
      {:error, %Error{} = error} -> {:error, error}
      _ -> {:error, Error.new(:not_found, %{kind: "session", id: session_id})}
    end
  end

  def access(_session_id, _user), do: {:error, Error.new(:invalid_params, %{field: "session_id"})}

  # An offer made before its owner's team turned offering off is not steered after it.
  defp owner_allowed(%Offer{owner_subject: subject}) do
    case Identity.get_user(subject) do
      %User{} = owner -> offering_allowed(owner)
      nil -> :ok
    end
  end

  @doc """
  The role a person holds on an offer, or `nil`. On a private session's, the narrower of
  the share's and their invitation's: somebody whose invitation was taken back holds none,
  whatever the laptop has yet to say.
  """
  @spec role(Offer.t(), User.t()) :: String.t() | nil
  def role(%Offer{owner_subject: subject}, %User{subject: subject}), do: "control"

  def role(%Offer{private: true} = offer, %User{subject: subject}) do
    shared = Enum.find_value(Offer.people(offer), &(&1["subject"] == subject && &1["role"]))

    case Invites.invitation(offer.session_id, subject) do
      %{role: invited} -> Relay.narrower(shared, invited)
      nil -> nil
    end
  end

  def role(%Offer{} = offer, %User{subject: subject}) do
    Enum.find_value(Offer.people(offer), &(&1["subject"] == subject && &1["role"]))
  end

  @doc "Whether a session is offered now: its row is here and its laptop is there."
  @spec offered?(String.t()) :: boolean()
  def offered?(session_id) do
    case get(session_id) do
      %Offer{} -> laptop(session_id) != nil
      nil -> false
    end
  end

  @doc "Whether the laptop is there now, and since when it is not."
  @spec presence(Offer.t()) :: {String.t(), DateTime.t() | nil}
  def presence(%Offer{} = offer) do
    if laptop(offer.session_id),
      do: {"online", nil},
      else: {"offline", gone_since(offer)}
  end

  # The connection writes the instant on the row before it lets go of its name, so a row
  # read before that write is read again. A connection that ended without writing (its
  # replica died) left no instant, and the row's last write stands for it.
  defp gone_since(%Offer{offline_since: %DateTime{} = since}), do: since

  defp gone_since(%Offer{} = offer) do
    row = get(offer.session_id) || offer
    row.offline_since || row.updated_at
  end

  @doc "Every offer `user` may see, as the listing rows `remote.list` answers."
  @spec rows(User.t()) :: [map()]
  def rows(%User{} = user), do: for({offer, role} <- visible(user), do: row(offer, role, user))

  # -- telling the people it concerns -----------------------------------------

  @topic "remote"

  @doc """
  Hear what changes in who may see which offer, and whether its laptop is there: a
  person's watch (`Troupe.Plane.Remote.Watch`) subscribes, and is sent
  `{:remote_changed, subjects}` naming the people a change concerns, on every replica.
  """
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Phoenix.PubSub.subscribe(Troupe.Plane.PubSub, @topic)

  @doc """
  Tell every watch that something changed for these people: an offer made, shared anew,
  withdrawn, or its laptop come or gone. Sent once the change is in force, the row
  written and the laptop's names held or let go, so a watch that reads again reads what
  is now true.
  """
  @spec changed([String.t()]) :: :ok
  def changed([]), do: :ok

  def changed(subjects) when is_list(subjects) do
    Phoenix.PubSub.broadcast(Troupe.Plane.PubSub, @topic, {:remote_changed, Enum.uniq(subjects)})
  end

  @doc """
  The people an offer concerns: its owner and everybody it is shared with, and on a private
  session's everybody invited into it, whose invitation says whether it is offered.
  """
  @spec concerned(Offer.t() | nil) :: [String.t()]
  def concerned(nil), do: []

  def concerned(%Offer{} = offer) do
    invited =
      if offer.private,
        do: offer.session_id |> Invites.of_session() |> Enum.map(& &1.subject),
        else: []

    Enum.uniq([offer.owner_subject | Enum.map(Offer.people(offer), & &1["subject"])] ++ invited)
  end

  @doc "What one person's laptop on `device` offers now, as rows."
  @spec offers_from(User.t(), String.t()) :: [Offer.t()]
  def offers_from(%User{subject: subject}, device) do
    Repo.all(from(o in Offer, where: o.owner_subject == ^subject and o.device == ^device))
  end

  @doc "One offer's row, or `nil`."
  @spec get(String.t() | nil) :: Offer.t() | nil
  def get(session_id) when is_binary(session_id), do: Repo.get(Offer, session_id)
  def get(_session_id), do: nil

  @doc "An offer as a listing row, for one person."
  @spec row(Offer.t(), String.t(), User.t()) :: map()
  def row(%Offer{} = offer, role, %User{} = user) do
    {state, since} = presence(offer)
    owner = Identity.get_user(offer.owner_subject)

    %{
      "id" => offer.session_id,
      "kind" => "remote",
      "owner" => offer.owner_subject,
      "owner_name" => owner && owner.display_name,
      "workspace" => offer.workspace,
      "state" => state,
      "offline_since" => since && DateTime.to_iso8601(since),
      # Why the laptop is away while it is: `stopped` or `offline`; `null` while it is there.
      "paused" => if(state == "offline", do: offer.paused_reason || "offline"),
      "offered_at" => DateTime.to_iso8601(offer.offered_at),
      "private" => offer.private == true,
      "your_role" => if(offer.owner_subject == user.subject, do: "owner", else: role),
      "shares" => if(offer.owner_subject == user.subject, do: Offer.people(offer))
    }
  end

  # -- the share --------------------------------------------------------------

  # Each person named by subject or email, at a role the relay carries. One the plane does
  # not know is refused by name rather than dropped: a share that silently reached fewer
  # people than were named is a share the laptop's person cannot trust.
  defp resolve(nil, _owner), do: {:ok, []}

  defp resolve(share, %User{} = owner) when is_list(share) do
    share
    |> Enum.reduce_while({:ok, []}, fn entry, {:ok, acc} ->
      case person(entry) do
        {:ok, %User{subject: subject}, _role} when subject == owner.subject ->
          {:cont, {:ok, acc}}

        {:ok, %User{} = person, role} ->
          resolved = %{
            "subject" => person.subject,
            "display_name" => person.display_name || person.subject,
            "email" => person.email,
            "role" => role
          }

          {:cont, {:ok, Enum.uniq_by(acc ++ [resolved], & &1["subject"])}}

        {:error, error} ->
          {:halt, {:error, error}}
      end
    end)
  end

  defp resolve(_share, _owner), do: {:error, Error.new(:invalid_params, %{field: "share"})}

  defp person(%{"person" => person} = entry) when is_binary(person) and person != "" do
    role = entry["role"] || "observe"

    cond do
      role not in Relay.roles() ->
        {:error, Error.new(:invalid_params, %{field: "share", value: role})}

      user = find_person(String.trim(person)) ->
        {:ok, user, role}

      true ->
        {:error,
         Error.new(:not_found, %{
           kind: "person",
           person: person,
           reason: "#{person} has not signed in to this plane, so cannot be shared with yet"
         })}
    end
  end

  defp person(_entry), do: {:error, Error.new(:invalid_params, %{field: "share"})}

  defp find_person("svc:" <> _ = _service), do: nil

  defp find_person(person) do
    case Identity.get_user(person) do
      %User{active: true} = user ->
        user

      _ ->
        Repo.one(
          from(u in User,
            where: fragment("lower(?)", u.email) == ^String.downcase(person) and u.active == true,
            limit: 1
          )
        )
    end
  end

  defp not_anothers(session_id, %User{subject: subject}) do
    case Repo.get(Offer, session_id) do
      %Offer{owner_subject: other} when other != subject ->
        {:error, Error.new(:conflict, %{session_id: session_id, reason: "offered by somebody else"})}

      _mine_or_none ->
        :ok
    end
  end

  defp session_id(id) when is_binary(id) do
    if SessionId.valid?(id),
      do: {:ok, id},
      else: {:error, Error.new(:invalid_params, %{field: "session_id", reason: "not a session id"})}
  end

  defp session_id(_id), do: {:error, Error.new(:invalid_params, %{field: "session_id"})}

  # A private session's offer: the laptop says so, having asked its person, and the plane's
  # own row of the session says so where there is one, whatever the laptop said.
  defp private?(session_id, params) do
    params["private"] == true or match?(%{kind: "private"}, Sessions.get(session_id))
  end

  defp label(name) when is_binary(name), do: name |> Path.basename() |> String.slice(0, 255)
  defp label(_name), do: nil
end
