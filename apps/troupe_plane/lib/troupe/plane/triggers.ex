defmodule Troupe.Plane.Triggers do
  @moduledoc """
  Sessions nobody starts by hand.

  A trigger is a caller, not a feature: firing one creates a session through
  `Harness.call("session.create", …)` *as the trigger's principal*, so every check a
  principal's own create would meet — the grant, the budget, the agent, the terms — is
  met, and the log's actor on the first input names the principal. This module adds
  the parts that are about the trigger rather than the session: rendering the prompt
  from the event, the idempotency key, the concurrency cap, letting the `notify`
  subjects in, and the run row a person reads afterwards.

  The plane stores the definition and the record. What decides *when* to fire is
  outside — Hatchet where it is deployed, `Triggers.Scheduler` for cron where it is
  not — and both reach the same `fire/4`.

  Every firing names a `Revision`: the trigger's document, frozen and content-addressed
  at the moment it fired. The row an admin edits is what the *next* firing will resolve;
  what a run says it ran is immutable. Resolution happens once, at the top of `fire/4`,
  which is what makes a firing that overlaps an edit use one document or the other and
  never a mixture — and is why it is not the scheduler's business: a webhook, an API
  call and a person's hand reach the same line.
  """

  import Ecto.Query

  alias Troupe.Plane.Audit
  alias Troupe.Plane.GitHub.Issue
  alias Troupe.Plane.GitHub.Policy, as: GitHubPolicy
  alias Troupe.Plane.{Harness, Identity, Principals, Proposals, Repo, Sessions}
  alias Troupe.Plane.Identity.{Team, User}
  alias Troupe.Plane.Proposals.Made
  alias Troupe.Plane.Sessions.Session
  alias Troupe.Plane.Triggers.{Chain, Notify, Own, Revision, Run, Signature, Template, Trigger}
  alias Troupe.Protocol.{Canonical, Digest, Error, Origin, PermissionRule, Principal, Text, Words}

  require Logger

  # An event is what a provider filter let through — an issue key, a title, a URL — and
  # this is the most of one a run will keep. A whole webhook body is not a record; it is
  # a place to hide instructions.
  @max_event_bytes 16_384

  # The most of each part of a run's finish its record keeps: a note handed back, not the
  # transcript, which stays in the session's log.
  @finish_part_bytes 4_096

  # What a rerun's run that ended well says where it published no version.
  @never_ran "its prompt was never run: its session went to sleep before a turn started"
  # A pod sends a hundred rows and one for the rest.
  @max_action_rows 101
  @action_counts ~w(ok failed refused stopped)
  @unpublished "ended without publishing a version"

  # Who ends a run whose session no pod holds: the fleet's sweep, not a person.
  @sweeper "system:sweeper"

  @term_keys ~w(budget_micros max_turns max_input_tokens max_output_tokens wall_clock_seconds approvals allow)

  # What `put/3` reads of what it is given: the document's fields, and the principal by
  # subject. `admin.trigger.put`'s schema declares these and the team, and a test holds
  # the two together, because a schema that named other things (it once said `kind`,
  # `schedule` and `prompt`) is a tool a model follows into a trigger that does nothing.
  @put_keys ~w(name principal profile agent enabled source prompt_template terms) ++
              ~w(visibility lifespan review notify notify_url notify_on_end concurrency)

  @doc "How large a run's event may be, encoded."
  @spec max_event_bytes() :: pos_integer()
  def max_event_bytes, do: @max_event_bytes

  @doc "The keys a trigger's `terms` may have, which `session.create` will check again."
  @spec term_keys() :: [String.t()]
  def term_keys, do: @term_keys

  @doc """
  What is wrong with a trigger's `terms.allow`, or `nil`: a list of at most
  16 per-tool rules as a configuration file writes them (`publish_artifact`,
  `shell(curl)`, `mcp(crm.list_deals)`), which its runs read as the trigger's own layer
  beside the profile's, so a profile's `ask` or `deny` still holds over each.
  """
  @spec allow_problem(term()) :: String.t() | nil
  def allow_problem(nil), do: nil

  def allow_problem(rules) when is_list(rules) and length(rules) <= 16 do
    Enum.find_value(rules, fn rule ->
      case PermissionRule.parse(rule) do
        {:ok, _rule} -> nil
        {:error, reason} -> reason
      end
    end)
  end

  def allow_problem(rules) when is_list(rules), do: "allow takes at most 16 rules"
  def allow_problem(_other), do: "allow is a list of rules, such as [\"publish_artifact\", \"shell(curl)\"]"

  @doc "The attributes `put/3` reads."
  @spec put_keys() :: [String.t()]
  def put_keys, do: @put_keys

  # -- definitions ------------------------------------------------------------

  @doc "A team's triggers, by name."
  @spec list(Team.t()) :: [Trigger.t()]
  def list(%Team{} = team) do
    Repo.all(from(t in Trigger, where: t.team_id == ^team.id, order_by: t.name))
  end

  @doc """
  Every team's triggers, each with its team, by team and name: what the GitOps pass
  compares the cluster against, and what bootstrapping a repository exports.
  """
  @spec list_all() :: [Trigger.t()]
  def list_all do
    Repo.all(
      from(t in Trigger,
        join: team in assoc(t, :team),
        order_by: [team.name, t.name],
        preload: [team: team]
      )
    )
  end

  @doc "One trigger of a team, by name."
  @spec get(Team.t(), String.t()) :: Trigger.t() | nil
  def get(%Team{} = team, name), do: Repo.get_by(Trigger, team_id: team.id, name: name)

  @doc "One trigger by id, or `nil`."
  @spec fetch(String.t()) :: Trigger.t() | nil
  def fetch(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> Repo.get(Trigger, uuid)
      :error -> nil
    end
  end

  @doc """
  Create or update a trigger by team and name.

  Partial: an existing trigger keeps every field the attributes leave out, which is how
  the panel's enable and disable buttons are the same call as the CLI's `put` of a whole
  file. The principal is named by subject and must belong to the team; the terms are
  checked with the same rules `session.create` will apply, so a bad one is refused when
  it is written rather than at three in the morning.
  """
  @spec put(Team.t(), map(), String.t()) :: {:ok, Trigger.t()} | {:error, Error.t()}
  def put(%Team{} = team, attrs, by) do
    attrs = Map.new(attrs, fn {key, value} -> {to_string(key), value} end)
    existing = attrs["name"] && get(team, attrs["name"])

    with {:ok, principal_id} <- principal_id(team, attrs, existing),
         :ok <- check_terms(attrs["terms"]) do
      # Beside the keys an administrator may put: the owner's own put names connections,
      # and no caller of theirs passes the parameter through.
      fields = ["connections" | @put_keys -- ["principal"]]

      (existing || %Trigger{team_id: team.id, created_by: by})
      |> Trigger.changeset(attrs |> Map.take(fields) |> Map.put("principal_id", principal_id))
      |> Repo.insert_or_update()
      |> case do
        {:ok, trigger} ->
          trigger = drop_dead_key(trigger)
          # A revision is made here rather than at the next firing, so that the diff an
          # admin is shown and the audit row that records it can both name the hash
          # somebody will later see on a run. `revise/2` makes nothing when the document
          # did not move, which is what makes a partial put of `enabled` free.
          {:ok, _revision} = revise(trigger, by)
          {:ok, trigger}

        {:error, changeset} ->
          {:error, Error.new(:invalid_params, %{reason: inspect(changeset.errors)})}
      end
    end
  end

  @doc """
  Make a team's trigger say what its `Trigger` resource says, in GitOps mode (Decision
  737), and revise it as `put/3` does, so its runs, its history and the audit trail work
  as they did when an administrator wrote it.

  Whole rather than partial: a resource is the whole document, so `attrs` carry every
  field, with the principal already resolved to its id. The row is updated in place, which
  is what keeps its id, and so its URL and its key, through every change the repository
  makes; the key, the last firing and who first made the row are the plane's and are left
  alone. Checked by the caller first: this only writes.
  """
  @spec follow(Team.t(), map(), String.t()) ::
          {:ok, Trigger.t(), Revision.t()} | {:error, Ecto.Changeset.t()}
  def follow(%Team{} = team, attrs, by) do
    {generation, attrs} = Map.pop(attrs, :resource_generation)

    existing = get(team, attrs.name)

    (existing || %Trigger{team_id: team.id, created_by: by})
    |> Trigger.changeset(attrs)
    |> Trigger.generation_changeset(generation)
    |> Repo.insert_or_update()
    |> case do
      {:ok, trigger} ->
        # A yes on this plane kept the files its runs start from under the name.
        if is_nil(existing), do: Chain.link(trigger)
        trigger = drop_dead_key(trigger)
        {:ok, revision} = revise(trigger, by)
        {:ok, trigger, revision}

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  @doc """
  Make a team's trigger say what a `Trigger` resource says, in direct mode, because an
  administrator asked: the first copy makes the row, a later one changes it in place.

  Whole, as `follow/3` is, with the principal resolved to its id, and checked by the
  caller first. The row records the resource and its generation, which a gitops pass's
  `resource_generation` is not: a copied row is never removed by anything but an
  administrator. In place, so the row keeps its id, URL, key, runs and revisions, and a
  document that moved is a new revision as a put's is.
  """
  @spec copy(Team.t(), map(), String.t(), integer() | nil, String.t()) ::
          {:ok, Trigger.t(), Revision.t()} | {:error, Ecto.Changeset.t()}
  def copy(%Team{} = team, attrs, resource, generation, by) do
    attrs = Map.drop(attrs, [:resource_generation, :team])

    (get(team, attrs.name) || %Trigger{team_id: team.id, created_by: by})
    |> Trigger.changeset(attrs)
    |> Trigger.copy_changeset(resource, generation)
    |> Repo.insert_or_update()
    |> case do
      {:ok, trigger} ->
        trigger = drop_dead_key(trigger)
        {:ok, revision} = revise(trigger, by)
        {:ok, trigger, revision}

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  # -- revisions --------------------------------------------------------------

  @doc """
  The revision of a trigger's document as it stands, made if it does not exist yet.

  Idempotent by content: a document that hashes to a revision this trigger already has
  returns that revision, so editing a template and editing it back lands on revision 1
  rather than making a third. Two callers racing produce one row, because the
  `(trigger_id, hash)` index decides it and the loser reads the winner's.
  """
  @spec revise(Trigger.t(), String.t() | nil) :: {:ok, Revision.t()}
  def revise(%Trigger{} = trigger, by \\ nil) do
    hash = Revision.hash(trigger)

    case Repo.get_by(Revision, trigger_id: trigger.id, hash: hash) do
      %Revision{} = revision ->
        {:ok, revision}

      nil ->
        insert_revision(trigger, hash, by)
    end
  end

  # Retried rather than locked: the two ways this collides are two callers with the same
  # document (the hash index, and the winner's row is the answer) and two callers with
  # different documents landing on the same number (the revision index, and the next
  # number is the answer). Both are settled by reading what is there, and neither is
  # worth an advisory lock on a table an admin writes to by hand a few times a week.
  defp insert_revision(trigger, hash, by, attempts \\ 5) do
    attrs =
      trigger
      |> Revision.document()
      |> Map.merge(%{
        "trigger_id" => trigger.id,
        "revision" => next_revision(trigger),
        "hash" => hash,
        "created_by" => by
      })

    case %Revision{} |> Revision.changeset(attrs) |> Repo.insert() do
      {:ok, revision} ->
        {:ok, revision}

      {:error, _changeset} when attempts > 1 ->
        case Repo.get_by(Revision, trigger_id: trigger.id, hash: hash) do
          %Revision{} = revision -> {:ok, revision}
          nil -> insert_revision(trigger, hash, by, attempts - 1)
        end

      {:error, changeset} ->
        raise "troupe plane: could not revise trigger #{trigger.name}: " <>
                inspect(changeset.errors)
    end
  end

  defp next_revision(trigger) do
    highest =
      Repo.one(
        from(r in Revision, where: r.trigger_id == ^trigger.id, select: max(r.revision))
      )

    (highest || 0) + 1
  end

  @doc "A trigger's revisions, newest first."
  @spec revisions(Trigger.t()) :: [Revision.t()]
  def revisions(%Trigger{} = trigger) do
    Repo.all(
      from(r in Revision, where: r.trigger_id == ^trigger.id, order_by: [desc: r.revision])
    )
  end

  @doc "One revision by id, or `nil`."
  @spec revision(String.t() | nil) :: Revision.t() | nil
  def revision(nil), do: nil

  def revision(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> Repo.get(Revision, uuid)
      :error -> nil
    end
  end

  @doc """
  Remove a trigger. Its runs go with it; the sessions they made do not; nor does the
  secret its sender signs with stay in transit.
  """
  @spec delete(Trigger.t()) :: :ok
  def delete(%Trigger{} = trigger) do
    Repo.delete_all(from(t in Trigger, where: t.id == ^trigger.id))
    if trigger.signature_version, do: destroy_secret(trigger)
    :ok
  end

  @doc "Every enabled trigger with a schedule, for the scheduler's tick."
  @spec scheduled() :: [Trigger.t()]
  def scheduled do
    Repo.all(
      from(t in Trigger,
        where: t.enabled and fragment("?->>'kind'", t.source) == "schedule",
        order_by: t.name
      )
    )
  end

  @doc """
  Every enabled trigger on a GitHub repository that sweeps the repository's open issues on
  a schedule (`source.sweep`), for the scheduler's tick.
  """
  @spec sweeping() :: [Trigger.t()]
  def sweeping do
    Repo.all(
      from(t in Trigger,
        where:
          t.enabled and fragment("?->>'kind'", t.source) == "webhook" and
            fragment("(?->>'repository') IS NOT NULL", t.source) and
            fragment("(?->>'sweep') IS NOT NULL", t.source),
        order_by: t.name
      )
    )
  end

  @doc """
  Every run on one issue of a GitHub repository, by any trigger, newest first, each with
  its session: what says whether the issue is being fixed, and how often it was tried.
  """
  @spec issue_runs(String.t(), integer()) :: [{Run.t(), Session.t() | nil}]
  def issue_runs(full_name, number) when is_binary(full_name) and is_integer(number) do
    Repo.all(
      from(r in Run,
        left_join: s in Session,
        on: s.id == r.session_id,
        where:
          fragment("lower(?->>'repository')", r.event) == ^String.downcase(full_name) and
            fragment("?->'issue'->>'number'", r.event) == ^Integer.to_string(number),
        order_by: [desc: r.fired_at],
        select: {r, s}
      )
    )
  end

  @doc """
  Whether a run holds a place against a cap: a session still to start, one thinking or
  acting, or one dormant with an approval pending. What the queries behind `fire/5` count.
  """
  @spec live?(Run.t(), Session.t() | nil) :: boolean()
  def live?(%Run{state: "created", session_id: nil}, _session), do: true
  def live?(%Run{state: "created"}, %Session{status: "waiting"}), do: true

  def live?(%Run{state: "created"}, %Session{state: "active", failed_reason: nil} = session),
    do: session.status not in ["done", "interrupted"]

  def live?(%Run{}, _session), do: false

  @doc """
  Record that the scheduler fired a trigger for a minute, if nobody has since.

  Conditional, so two schedulers — a replica that thinks it is the singleton and one that
  actually is — advance the mark once between them; the idempotency key is the second
  line, and the reason a double tick is a wasted query rather than a second session.
  """
  @spec mark_fired(Trigger.t(), DateTime.t()) :: boolean()
  def mark_fired(%Trigger{} = trigger, at) do
    {count, _} =
      Repo.update_all(
        from(t in Trigger,
          where: t.id == ^trigger.id and (is_nil(t.last_fired_at) or t.last_fired_at < ^at)
        ),
        set: [last_fired_at: at]
      )

    count == 1
  end

  # -- the trigger's own key --------------------------------------------------

  @doc """
  Mint a key for a trigger, replacing whatever it had.

  Returned once, in the clear, and never again: the row holds a salted hash and a salt,
  and neither reconstructs it. Rotation is the same call as creation — there is no
  "create key" beside a "rotate key", because the two differ only in whether a previous
  key existed, and a caller should not have to know that to do the right thing.

  The old key stops working the moment this returns. That is deliberate and is the point
  of a rotation: an overlap window would mean a key somebody rotated *because it leaked*
  goes on working for as long as the window lasts.
  """
  @spec rotate_key(Trigger.t(), String.t()) :: {:ok, Trigger.t(), String.t()}
  def rotate_key(%Trigger{} = trigger, by) do
    {key, hash, salt} = mint_key()

    {:ok, trigger} =
      trigger
      |> Trigger.key_changeset(%{
        key_hash: hash,
        key_salt: salt,
        key_rotated_at: DateTime.utc_now(),
        key_rotated_by: by
      })
      |> Repo.update()

    {:ok, trigger, key}
  end

  # A trigger that stops taking a key loses the one it had, and its sender's signature with
  # it: neither opened anything any more, and kept, a listing said the trigger had them. One
  # changed back to a webhook is given a new key by a rotation, as any webhook made another
  # way is.
  defp drop_dead_key(%Trigger{} = trigger) do
    if keyed?(trigger), do: trigger, else: trigger |> drop_key() |> drop_signature()
  end

  defp drop_key(%Trigger{key_hash: nil} = trigger), do: trigger

  defp drop_key(trigger) do
    trigger
    |> Trigger.key_changeset(%{
      key_hash: nil,
      key_salt: nil,
      key_rotated_at: nil,
      key_rotated_by: nil
    })
    |> Repo.update!()
  end

  @doc """
  The trigger this id and key name, or `nil`.

  One trigger, by id, and the key is checked against that row alone — there is no
  lookup by key, because a key that could find its own trigger would be a key an
  attacker could enumerate the table with. A trigger with no key is not reachable
  through this door at all: a `nil` hash matches nothing, rather than matching a caller
  who presents nothing.
  """
  @spec by_key(String.t(), String.t()) :: Trigger.t() | nil
  def by_key(id, key) when is_binary(id) and is_binary(key) do
    case fetch(id) do
      %Trigger{key_hash: hash, key_salt: salt} = trigger when is_binary(hash) and is_binary(salt) ->
        if keyed?(trigger) and key_matches?(trigger, key), do: trigger

      _none ->
        nil
    end
  end

  def by_key(_id, _key), do: nil

  @doc """
  Whether a trigger is one its own key fires: a webhook that names no GitHub repository.

  A schedule is fired by the plane's clock, a repository's trigger by the App's signed
  deliveries, and a manual one by a person or a principal who signed in. A key on any of
  those would be a second door, through which whoever held it fired the trigger with any
  event body they liked. So none is minted for them, and one they still carry from before
  their source changed opens nothing.
  """
  @spec keyed?(Trigger.t()) :: boolean()
  def keyed?(%Trigger{source: %{"kind" => "webhook"} = source}), do: not Issue.repository?(source)
  def keyed?(%Trigger{}), do: false

  # 256 bits, URL-safe so it survives a shell, a YAML file and a CI secret store. Prefixed
  # so that a key found in a log or a repository says what it is and what to rotate — the
  # thing a scanner looks for and a person needs to be told.
  defp mint_key do
    key = "twk_" <> (32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false))
    salt = 16 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
    {key, key_hash(salt, key), salt}
  end

  defp key_hash(salt, key),
    do: Digest.sha256(salt <> key)

  defp key_matches?(%Trigger{key_hash: hash, key_salt: salt}, key) do
    presented = key_hash(salt, key)
    byte_size(presented) == byte_size(hash) and :crypto.hash_equals(presented, hash)
  end

  # -- the sender's signature -------------------------------------------------

  @doc """
  Set the sender's signature a webhook trigger checks beside its key, replacing whatever it
  had, from what `Signature.read/2` made of the request: the scheme, the header, and a
  secret pasted from the sender, or `nil` to have one minted. Answers the minted secret
  once, or `nil` for a pasted one, which the caller already holds.

  The secret goes into transit as the next version of the trigger's own HMAC key, and the
  old one stops verifying the moment this returns, as an old key does.
  """
  @spec rotate_signature(Trigger.t(), map(), String.t()) ::
          {:ok, Trigger.t(), String.t() | nil} | {:error, term()}
  def rotate_signature(%Trigger{} = trigger, %{scheme: scheme, header: header} = read, by) do
    minted = if is_nil(read.secret), do: Signature.mint(scheme)

    with {:ok, version} <- Signature.store(trigger.id, scheme, read.secret || minted) do
      {:ok, trigger} =
        trigger
        |> Trigger.signature_changeset(%{
          signature_scheme: scheme,
          signature_header: header,
          signature_version: version,
          signature_rotated_at: DateTime.utc_now(),
          signature_rotated_by: by
        })
        |> Repo.update()

      {:ok, trigger, minted}
    end
  end

  @doc """
  Stop a trigger checking a sender's signature, and take the secret out of transit. A
  transit that does not answer leaves the key there, said in the log; the row no longer
  names it, so nothing asks it for an HMAC again.
  """
  @spec drop_signature(Trigger.t()) :: Trigger.t()
  def drop_signature(%Trigger{signature_version: nil} = trigger), do: trigger

  def drop_signature(%Trigger{} = trigger) do
    destroy_secret(trigger)

    trigger
    |> Trigger.signature_changeset(%{
      signature_scheme: nil,
      signature_header: nil,
      signature_version: nil,
      signature_rotated_at: nil,
      signature_rotated_by: nil
    })
    |> Repo.update!()
  end

  defp destroy_secret(trigger) do
    case Signature.destroy(trigger.id) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "troupe plane: the signature secret of trigger #{trigger.id} is still in transit " <>
            "(#{Signature.transit_name(trigger.id)}): #{inspect(reason)}"
        )
    end
  end

  @doc "Whether any trigger checks a sender's signature, whose secret is in transit."
  @spec signatures?() :: boolean()
  def signatures? do
    Repo.exists?(from(t in Trigger, where: not is_nil(t.signature_version)))
  rescue
    error ->
      Logger.warning("troupe plane: could not read the triggers: #{inspect(error)}")
      false
  catch
    :exit, reason ->
      Logger.warning("troupe plane: could not read the triggers: #{inspect(reason)}")
      false
  end

  @doc "A trigger's signature by scheme and header, never the secret; `nil` for none."
  @spec signature(Trigger.t()) :: %{scheme: String.t(), header: String.t()} | nil
  def signature(%Trigger{signature_version: version} = trigger) when is_integer(version) do
    if keyed?(trigger), do: %{scheme: trigger.signature_scheme, header: trigger.signature_header}
  end

  def signature(%Trigger{}), do: nil

  @doc """
  The trigger this id names, if the delivery carries the signature its scheme asks for, or
  `nil`; one with no signature matches nothing. `headers` are the request's by lower-case
  name, `body` the bytes as they arrived. A transit that did not answer is `nil` as well,
  said in the log, so that no answer tells a caller which triggers check a signature.
  """
  @spec by_signature(String.t(), map(), binary()) :: Trigger.t() | nil
  def by_signature(id, headers, body) when is_binary(id) and is_binary(body) do
    with %Trigger{} = trigger <- fetch(id),
         %{} = signature <- signature(trigger),
         :ok <- verify_signature(signature, trigger, headers, body) do
      trigger
    else
      _refused -> nil
    end
  end

  defp verify_signature(signature, trigger, headers, body) do
    case Signature.verify(signature, trigger.id, headers, body, System.os_time(:second)) do
      {:error, reason} ->
        Logger.warning(
          "troupe plane: transit could not check a delivery to trigger #{trigger.id}: " <>
            inspect(reason)
        )

        :refused

      answer ->
        answer
    end
  end

  @doc """
  The trigger a caller names, if the caller may fire it.

  A principal may fire the triggers that run as it, and nothing else; a person may fire
  the triggers of the teams they administer. Named by id, by `name`, or by `team/name`
  when a person administers several teams with a trigger of that name.
  """
  @spec for_caller(term(), User.t()) :: {:ok, Trigger.t()} | {:error, Error.t()}
  def for_caller(nil, _user), do: {:error, Error.new(:invalid_params, %{missing: "trigger"})}

  def for_caller(ref, %User{kind: "service", principal: principal}) when is_binary(ref) do
    case find(ref, [principal.team_id]) do
      {:ok, %Trigger{principal_id: id} = trigger} when id == principal.id -> {:ok, trigger}
      {:ok, _other} -> {:error, Error.new(:not_found, %{trigger: ref})}
      error -> error
    end
  end

  def for_caller(ref, %User{} = user) when is_binary(ref) do
    find(ref, user |> Identity.teams_administered_by() |> Enum.map(& &1.id))
  end

  def for_caller(other, _user), do: {:error, Error.new(:invalid_params, %{trigger: other})}

  @doc """
  The trigger a reference names within the teams given, by id, `team/name` or `name`, as
  `for_caller/2` reads one; whether the caller may act on it is the caller's question.
  """
  @spec named(term(), [String.t()]) :: {:ok, Trigger.t()} | {:error, Error.t()}
  def named(ref, team_ids) when is_binary(ref), do: find(ref, team_ids)
  def named(nil, _team_ids), do: {:error, Error.new(:invalid_params, %{missing: "trigger"})}
  def named(other, _team_ids), do: {:error, Error.new(:invalid_params, %{trigger: other})}

  defp find(ref, team_ids) do
    case candidates(ref, team_ids) do
      [trigger] ->
        {:ok, trigger}

      [] ->
        {:error, Error.new(:not_found, %{trigger: ref})}

      several ->
        names = Enum.map(several, &"#{team_name(&1)}/#{&1.name}")
        {:error, Error.new(:invalid_params, %{reason: "name the team too", triggers: names})}
    end
  end

  # By id, by `team/name`, or by `name` alone, and only within the teams given.
  defp candidates(ref, team_ids) do
    case {Ecto.UUID.cast(ref), String.split(ref, "/", parts: 2)} do
      {{:ok, uuid}, _} ->
        Repo.all(from(t in Trigger, where: t.id == ^uuid and t.team_id in ^team_ids))

      {:error, [team_name, name]} ->
        Repo.all(
          from(t in Trigger,
            join: team in Team,
            on: team.id == t.team_id,
            where: team.name == ^team_name and t.name == ^name and t.team_id in ^team_ids
          )
        )

      {:error, [name]} ->
        Repo.all(from(t in Trigger, where: t.name == ^name and t.team_id in ^team_ids))
    end
  end

  # -- firing -----------------------------------------------------------------

  # How long after a firing a POST without a key of its own is a retry of it.
  @window_seconds 60

  # How long a repeat waits for the session of a firing still making it. A create is a few
  # writes and a placement, so one still going after five seconds is stuck.
  @making_ms 5_000
  @making_poll_ms 50

  # The transaction lock every decision on a run on a GitHub repository is counted under:
  # its profile's and its team's caps are across triggers, which no one trigger's row
  # covers. An arbitrary constant, named rather than inlined.
  @repository_runs_lock 7_461_933_012

  # How long a run may sit with no session before the plane ends it (`end_unmade/1`). A
  # create is a few writes and a placement, seconds; a run with none after ten minutes is
  # one whose request ended between its row and its session.
  @unmade_seconds 600

  @type fired :: %{
          trigger: Trigger.t(),
          revision: Revision.t(),
          run: Run.t(),
          session: Session.t() | nil,
          endpoint: map() | nil
        }

  @doc """
  Fire a trigger: one run per idempotency key, one session per run, at most
  `concurrency` live at once.

  The run row is written *first*, so two callers racing on one key are decided by the
  unique index rather than by luck: the loser reads the winner's run and is handed the
  same session with a fresh token. A run the cap refused is recorded as `skipped` with
  no session, so the record shows the cron fired and says why nothing happened. A run
  whose create failed is retried by the next call with the same key, which is what lets
  an executor retry blindly.

  The revision is resolved **once**, here, before anything is written. A firing that
  overlaps an edit therefore uses the document as it was or as it became, and never a
  mixture — and a run that is retried re-reads the revision it recorded rather than
  picking up whatever the row says today, so a run names exactly one revision for as
  long as it exists.
  """
  @spec fire(Trigger.t(), String.t(), String.t(), map(), String.t()) ::
          {:ok, fired()} | {:error, Error.t()}
  def fire(%Trigger{enabled: false} = trigger, _source, _key, _event, _by),
    do: {:error, disabled(trigger)}

  def fire(%Trigger{} = trigger, source, key, event, by)
      when is_binary(source) and is_binary(key) and is_map(event) do
    with :ok <- check_source(source),
         :ok <- check_event(event) do
      case Repo.get_by(Run, idempotency_key: key) do
        nil ->
          {:ok, revision} = revise(trigger)
          fire_new(trigger, revision, source, key, event, by)

        %Run{trigger_id: id} = run when id == trigger.id ->
          replay(trigger, run)

        %Run{} ->
          {:error, Error.new(:conflict, %{reason: "that key belongs to another trigger"})}
      end
    end
  end

  @doc """
  Fire a trigger for a caller that sent no idempotency key: a firing within a minute of
  one before it, against the same revision, is that one's run, as `fire/5` with its key.

  A minute from the firing it repeats, not the clock's minute, which split a POST at :59
  from its retry a second later into two runs, the second skipped under the cap the
  first held. An executor that retries a failed POST blindly gets the run it already
  made; one that means two firings sends its own key and gets two. The revision is in
  it so that a firing which overlaps an edit is a new run: the second POST is asking for
  something different from the first, whatever the clock says.

  Which run a firing is is decided under the trigger's row lock, so two that race, on
  either side of a minute's turn or not, are one run. `now` is the firing's moment.
  """
  @spec fire_in_window(Trigger.t(), String.t(), map(), String.t(), DateTime.t()) ::
          {:ok, fired()} | {:error, Error.t()}
  def fire_in_window(trigger, source, event, by, now \\ DateTime.utc_now()),
    do: windowed(trigger, source, nil, event, by, now)

  @doc """
  Fire a trigger by a person's hand: a firing within a minute of one before it under the
  same `window` is that one's run, as for a webhook's retry in `fire_in_window/5`.

  `window` names the person and what they asked for: the trigger for a run by hand
  (`manual:<trigger>:<subject>:`), the trigger and the issue for the console's "fix this"
  (`fix:<trigger>:<issue>:<subject>:`). A new run's key is the window and the instant it
  fired. A second click, or a retry of a call whose answer was lost, is the run the first
  made on either side of the clock's minute, and a click a minute on is a run of its own.
  """
  @spec fire_by_hand(Trigger.t(), String.t(), map(), String.t(), DateTime.t()) ::
          {:ok, fired()} | {:error, Error.t()}
  def fire_by_hand(trigger, window, event, by, now \\ DateTime.utc_now()) when is_binary(window),
    do: windowed(trigger, "manual", window, event, by, now)

  @doc """
  Run a trigger now by a person's hand, as one run of it: `manual`, in the window that
  names the trigger and the person (`by_hand_window/2`), the event saying who and when.
  An administrator's run from the console and a person's run of their own are both this.
  """
  @spec run_by_hand(Trigger.t(), String.t(), DateTime.t()) :: {:ok, fired()} | {:error, Error.t()}
  def run_by_hand(%Trigger{} = trigger, by, now \\ DateTime.utc_now()) when is_binary(by) do
    at = now |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    event = %{"kind" => "manual", "by" => by, "at" => at}
    fire_by_hand(trigger, by_hand_window(trigger, by), event, by, now)
  end

  @doc "The window a person's run by hand of a trigger is drawn in, which its audit records."
  @spec by_hand_window(Trigger.t(), String.t()) :: String.t()
  def by_hand_window(%Trigger{id: id}, by), do: "manual:#{id}:#{by}:"

  @doc """
  Whether a firing under `window` at `now` repeats `run`: the run was fired under the same
  window less than a minute before, so it is the run the firing gets, not a second.
  """
  @spec repeats?(Run.t(), String.t(), DateTime.t()) :: boolean()
  def repeats?(%Run{idempotency_key: key, fired_at: at}, window, %DateTime{} = now),
    do:
      String.starts_with?(key, window) and
        DateTime.compare(at, DateTime.add(now, -@window_seconds, :second)) == :gt

  defp windowed(%Trigger{enabled: false} = trigger, _source, _window, _event, _by, _now),
    do: {:error, disabled(trigger)}

  defp windowed(%Trigger{} = trigger, source, window, event, by, %DateTime{} = now)
       when is_binary(source) and is_map(event) do
    with :ok <- check_source(source),
         :ok <- check_event(event) do
      {:ok, revision} = revise(trigger)
      window = window || "#{source}:#{trigger.id}:#{revision.hash}:"

      case window_run(trigger, revision, source, window, event, by, now) do
        {:ok, {:repeat, run}} ->
          replay(trigger, run)

        {:ok, {:new, run}} ->
          start(trigger, revision, run)

        {:error, changeset} ->
          {:error, Error.new(:invalid_params, %{reason: inspect(changeset.errors)})}
      end
    end
  end

  # Under the trigger's row, so the firing that comes second, by a moment or across a
  # minute's turn, reads the run the first wrote.
  defp window_run(trigger, revision, source, window, event, by, now) do
    Repo.transaction(fn ->
      lock(trigger)

      with nil <- in_window(trigger, window, now),
           key = window <> DateTime.to_iso8601(now),
           {:ok, run} <- insert_run(trigger, revision, source, key, event, by, now) do
        {:new, run}
      else
        %Run{} = run -> {:repeat, run}
        {:error, changeset} -> Repo.rollback(changeset)
      end
    end)
  end

  defp lock(trigger) do
    _locked =
      Repo.one(from(t in Trigger, where: t.id == ^trigger.id, select: t.id, lock: "FOR UPDATE"))

    :ok
  end

  # The latest firing of this trigger under the window, within a minute before `now` or
  # after it: one that took the lock first may have read the clock after this one did. The
  # window keys before these were the minute's, under the same prefix, so a firing from just
  # before an upgrade is found as well. What follows the prefix is an instant, so a person
  # whose subject is another's and more (`ab` and `ab:c`) has a window of their own.
  defp in_window(trigger, window, now) do
    since = DateTime.add(now, -@window_seconds, :second)

    from(r in Run,
      where:
        r.trigger_id == ^trigger.id and r.fired_at > ^since and
          like(r.idempotency_key, ^(like_escaped(window) <> "%")),
      order_by: [desc: r.fired_at]
    )
    |> Repo.all()
    |> Enum.find(&instant?(String.replace_prefix(&1.idempotency_key, window, "")))
  end

  defp like_escaped(text), do: String.replace(text, ["\\", "%", "_"], &("\\" <> &1))

  defp instant?(text), do: match?({:ok, _at, _offset}, DateTime.from_iso8601(text))

  defp disabled(trigger),
    do: Error.new(:forbidden, %{reason: "trigger is disabled", trigger: trigger.name})

  defp fire_new(trigger, revision, source, key, event, by) do
    case insert_run(trigger, revision, source, key, event, by, DateTime.utc_now()) do
      {:ok, run} ->
        start(trigger, revision, run)

      {:error, changeset} ->
        # The unique key said somebody else fired first, between our lookup and our
        # insert. Their run is the run.
        if duplicate_key?(changeset),
          do: replay(trigger, Repo.get_by!(Run, idempotency_key: key)),
          else: {:error, Error.new(:invalid_params, %{reason: inspect(changeset.errors)})}
    end
  end

  defp insert_run(trigger, revision, source, key, event, by, fired_at) do
    attrs = %{
      trigger_id: trigger.id,
      revision_id: revision.id,
      idempotency_key: key,
      fired_at: fired_at,
      fired_by: by,
      source: source,
      event: event,
      # Over the payload as it arrived, not over what the run kept. `event` is capped at
      # 16 KiB on purpose; a digest taken after the cap would answer "same" for two
      # firings that differed only past the cut.
      payload_digest: Canonical.hash(event),
      state: "created",
      kind: kind_of(Chain.made?(trigger))
    }

    %Run{} |> Run.changeset(attrs) |> Repo.insert()
  end

  defp start(trigger, revision, run) do
    case admit(trigger, revision, run) do
      {:ok, %Run{} = run} -> create(trigger, revision, run)
      {:ok, {:skipped, run, why}} -> skipped(trigger, revision, run, why)
    end
  end

  # Counted under the trigger's row, and a run on a repository under the lock its caps are
  # counted under across triggers as well, so firings that race are decided one after the
  # other: each counts the runs of the others still deciding as live, and one decided
  # skipped as not. Counted apart, each could count the others and none would start. A run
  # admitted is live from here until its session is made or its create fails, the retry
  # of a failed one included.
  defp admit(trigger, revision, run) do
    Repo.transaction(fn ->
      lock(trigger)

      if Issue.repository?(trigger.source),
        do: Repo.query!("SELECT pg_advisory_xact_lock($1)", [@repository_runs_lock])

      cond do
        live_runs(trigger, run) >= revision.concurrency ->
          skip(run, concurrency_reason(trigger, revision.concurrency))

        over = over_repository_cap(trigger, revision, run) ->
          skip(run, over)

        run.state == "created" ->
          run

        true ->
          run |> Run.changeset(%{state: "created"}) |> Repo.update!()
      end
    end)
  end

  # Live is created, running or waiting: a session still to start, one thinking or
  # acting, or one dormant with an approval pending — that last still counts, because
  # a person has not finished with it and a second one would be a second question. A
  # turn the harness stopped is a run that failed, and holds no place.
  defp live_runs(trigger, %Run{id: except}) do
    Repo.one(from(r in live(trigger), where: r.id != ^except, select: count(r.id))) || 0
  end

  defp live(trigger) do
    from(r in Run,
      left_join: s in Session,
      on: s.id == r.session_id,
      where:
        r.trigger_id == ^trigger.id and r.state == "created" and
          (is_nil(r.session_id) or s.status == "waiting" or
             (s.state == "active" and s.status not in ["done", "interrupted"] and
                is_nil(s.failed_reason)))
    )
  end

  @doc """
  The newest of a trigger's runs that is still live, as its cap counts them: a session
  still to start, one thinking or acting, or one waiting on a person. `nil` when none is.
  """
  @spec going(Trigger.t()) :: Run.t() | nil
  def going(%Trigger{} = trigger),
    do: Repo.one(from(r in live(trigger), order_by: [desc: r.fired_at], limit: 1))

  # A run on a GitHub repository counts against the fix loop's caps as well as its
  # trigger's own: the runs on a repository its profile (`spec.github.maxRuns`) and its
  # team (`github.max_runs`) allow at once, across every trigger of theirs. Live as above.
  defp over_repository_cap(trigger, revision, run) do
    if Issue.repository?(trigger.source) do
      GitHubPolicy.over_runs_cap(revision.profile, trigger.team_id, fn narrow ->
        live_repository_runs(run, narrow)
      end)
    end
  end

  # Counted in two halves, the runs still waiting for their session and the runs whose
  # session is live, because a run keeps `created` after its session ends: asked as one,
  # the count reads every run there ever was, under the lock each firing on a repository
  # waits for. Apart, each half starts from its few rows, through an index on each; one
  # statement still, so a run whose session is made between the halves is counted once.
  defp live_repository_runs(%Run{id: except}, narrow) do
    query =
      from(r in Run,
        join: t in Trigger,
        on: t.id == r.trigger_id,
        join: v in Revision,
        on: v.id == r.revision_id,
        left_join: s in Session,
        on: s.id == r.session_id,
        where:
          r.id != ^except and r.state == "created" and
            fragment("(?->>'repository') IS NOT NULL", t.source),
        select: %{runs: count(r.id)}
      )

    pending = from([r, _t, _v, _s] in query, where: is_nil(r.session_id))

    going =
      from([r, _t, _v, s] in query,
        where:
          not is_nil(r.session_id) and
            (s.status == "waiting" or
               (s.state == "active" and s.status not in ["done", "interrupted"] and
                  is_nil(s.failed_reason)))
      )

    both = union_all(narrow_runs(pending, narrow), ^narrow_runs(going, narrow))

    Repo.one(from(c in subquery(both), select: type(coalesce(sum(c.runs), 0), :integer))) || 0
  end

  defp narrow_runs(query, profile: profile),
    do: from([_r, _t, v, _s] in query, where: v.profile == ^profile)

  defp narrow_runs(query, team_id: team_id),
    do: from([_r, t, _v, _s] in query, where: t.team_id == ^team_id)

  # The run keeps why it started nothing, so the Runs screen and a delivery's outcome can
  # say it, and not only the plane's log.
  defp skip(run, why) do
    {:skipped, run |> Run.changeset(%{state: "skipped", reason: why}) |> Repo.update!(), why}
  end

  defp skipped(trigger, revision, run, why) do
    Logger.info("troupe plane: trigger #{trigger.name} fired over a cap (#{why}); skipped")
    {:ok, fired(trigger, revision, run, nil, nil)}
  end

  defp concurrency_reason(trigger, 1),
    do: "#{trigger.name} allows 1 run at once (concurrency), and one is going"

  defp concurrency_reason(trigger, cap),
    do: "#{trigger.name} allows #{cap} runs at once (concurrency), and that many are going"

  defp create(trigger, revision, run) do
    with {:ok, user, principal} <- principal_user(revision),
         {:ok, from} <- Chain.source(trigger),
         {:ok, endpoint} <-
           Harness.call(
             "session.create",
             create_params(trigger, revision, run, principal),
             run_context(user, from, private_to(trigger, revision, from))
           ) do
      session_id = endpoint["session_id"]

      let_in_all(user, session_id, revision)

      {:ok, run} =
        run
        |> Run.changeset(
          Map.merge(
            %{session_id: session_id, state: "created", reason: nil},
            started_from(from)
          )
        )
        |> Repo.update()

      # The session says whose run it is as fields a client reads, not only as its origin.
      Repo.update_all(from(s in Session, where: s.id == ^session_id),
        set: [trigger_id: trigger.id, run_id: run.id]
      )

      {:ok, fired(trigger, revision, run, Sessions.get(session_id), endpoint)}
    else
      {:error, %Error{} = error} ->
        # Recorded, so the run shows what happened and the next call with the same key
        # tries again rather than being told this is the run.
        {:ok, _} =
          run |> Run.changeset(%{state: "failed", reason: why(error)}) |> Repo.update()

        Logger.warning("troupe plane: trigger #{trigger.name} could not create: #{error.message}")
        {:error, error}
    end
  end

  # A rerun's run starts on the files the chain's head holds, and is as sensitive as the
  # session they come from. A run that may use its owner's connections, or that starts from
  # files such a run held, is that person's alone.
  defp run_context(user, nil, private_to), do: private(context(user), private_to)

  defp run_context(user, from, private_to),
    do:
      context(user)
      |> private(private_to)
      |> Map.merge(%{rerun_from: from, sensitive_from: from.session})

  defp private(context, nil), do: context
  defp private(context, subject), do: Map.put(context, :private_to, subject)

  defp private_to(trigger, revision, from) do
    inherited = from && from.session.private_to

    if revision.connections == [],
      do: inherited,
      else: Own.owner_of(trigger) || inherited
  end

  # Who is let into a run: those the revision names, and of a run that is one person's,
  # that person alone.
  defp let_in_all(user, session_id, revision) do
    case Sessions.get(session_id) do
      %Session{private_to: to} when is_binary(to) ->
        let_in(user, session_id, to)

      _team ->
        revision.notify
        |> Enum.reject(&Identity.removed_owner(&1, revision.inserted_at))
        |> Enum.each(&let_in(user, session_id, &1))
    end
  end

  defp started_from(nil), do: %{}

  defp started_from(%{session: session, seq: seq}),
    do: %{started_from_session_id: session.id, started_from_seq: seq}

  # Why a run could not start, in the error's words, cut to what a card shows.
  defp why(%Error{data: %{reason: reason}}) when is_binary(reason), do: Text.cut(reason, 500)
  defp why(%Error{message: message}), do: Text.cut(message, 500)

  # The same key again. A skipped run stays skipped; a failed one is retried, counted
  # against the caps as a firing is, so its session is not one past them; a run with
  # a session is handed that session and a token minted now, because the one minted the
  # first time has almost certainly expired.
  #
  # Every branch reads the run's own revision rather than resolving the trigger's
  # current one: a retry of a failed create is the same run, and a run that named two
  # documents would be exactly the provenance this table exists to prevent.
  defp replay(trigger, %Run{} = run), do: replay(trigger, revision_of(run), run)

  defp replay(trigger, revision, %Run{state: "skipped"} = run) do
    {:ok, fired(trigger, revision, run, nil, nil)}
  end

  defp replay(trigger, revision, %Run{state: "failed", session_id: nil} = run) do
    start(trigger, revision, run)
  end

  # Neither skipped nor failed and no session yet: the firing that wrote it is making its
  # session, in another request, and this one overtook it. It is waited for, so a retry
  # is answered with the session the first one gets; one still being made after that is
  # a duplicate, and the answer names the run.
  defp replay(trigger, revision, %Run{session_id: nil} = run) do
    case made(run, @making_ms) do
      %Run{state: "created", session_id: nil} ->
        {:error,
         Error.new(:conflict, %{
           reason: "the run this firing repeats is still starting its session",
           run: run.id
         })}

      settled ->
        replay(trigger, revision, settled)
    end
  end

  defp replay(trigger, revision, %Run{session_id: session_id} = run) do
    with {:ok, user, _principal} <- principal_user(revision),
         {:ok, endpoint} <-
           Harness.call("token.mint", %{"session_id" => session_id}, context(user)) do
      {:ok, fired(trigger, revision, run, Sessions.get(session_id), endpoint)}
    end
  end

  defp made(run, left) do
    case Repo.get(Run, run.id) do
      %Run{state: "created", session_id: nil} when left > 0 ->
        Process.sleep(@making_poll_ms)
        made(run, left - @making_poll_ms)

      %Run{} = now ->
        now

      nil ->
        run
    end
  end

  @doc """
  End every run that has had no session for ten minutes. Its request ended between the
  run's row and its session, a crash or a replica going down, and nothing else would end
  it: it held a place against its trigger's cap for good, and a repeat of it was told it
  was still starting its session. Ended `failed`, the reason on the row, and audited; the
  next call with its key makes its session, as after any create that failed. The
  scheduler's tick runs this. Answers the runs it ended.
  """
  @spec end_unmade(DateTime.t()) :: [Run.t()]
  def end_unmade(now \\ DateTime.utc_now()) do
    since = DateTime.add(now, -@unmade_seconds, :second)

    reason =
      "no session was made for it in #{div(@unmade_seconds, 60)} minutes: the request that " <>
        "fired it ended first, and the plane ended the run"

    from(r in Run,
      where: r.state == "created" and is_nil(r.session_id) and r.updated_at < ^since,
      preload: [trigger: :team]
    )
    |> Repo.all()
    # Only where it is still so: a create that finished late has made its session.
    |> Enum.filter(fn run ->
      {ended, _} =
        Repo.update_all(
          from(r in Run,
            where: r.id == ^run.id and r.state == "created" and is_nil(r.session_id)
          ),
          set: [state: "failed", reason: reason, updated_at: now]
        )

      ended == 1
    end)
    |> Enum.map(fn %Run{trigger: trigger} = run ->
      {:ok, _} =
        Audit.record("scheduler", "trigger.run.end", "#{trigger.team.name}/#{trigger.name}", %{
          "run" => run.id,
          "reason" => reason
        })

      Logger.warning("troupe plane: trigger #{trigger.name}'s run #{run.id} ended: #{reason}")
      %{run | state: "failed", reason: reason}
    end)
  end

  defp fired(trigger, revision, run, session, endpoint) do
    %{trigger: trigger, revision: revision, run: run, session: session, endpoint: endpoint}
  end

  # A run always has one — the column is not null and the migration backfilled every row
  # that predates it — but a `Repo.get` that answered `nil` here would be a silent fall
  # back to the mutable row, so it raises instead.
  defp revision_of(%Run{revision_id: id, id: run_id}) do
    case Repo.get(Revision, id) do
      %Revision{} = revision -> revision
      nil -> raise "troupe plane: run #{run_id} names revision #{id}, which is gone"
    end
  end

  defp create_params(trigger, revision, run, principal) do
    values = %{
      "event" => run.event,
      "trigger" => %{"name" => trigger.name, "profile" => revision.profile},
      "run" => %{
        "idempotency_key" => run.idempotency_key,
        "fired_at" => DateTime.to_iso8601(run.fired_at),
        "revision" => revision.revision,
        "revision_hash" => revision.hash
      }
    }

    %{
      "profile" => revision.profile,
      "team" => team_name(trigger),
      "title" => title(trigger, run),
      "prompt" => prompt(revision, run, values),
      "visibility" => revision.visibility,
      # How long the run's session lasts; a throwaway one waits for its review before the
      # plane's sweep may erase it.
      "lifespan" => revision.lifespan,
      "terms" => revision.terms,
      "origin" =>
        Origin.trigger(
          trigger.name,
          source: run.source,
          idempotency_key: run.idempotency_key,
          revision: revision.hash,
          payload_digest: run.payload_digest,
          review: revision.review,
          # Who fired it, and on whose authority. The principal is the actor; its sponsor
          # is the person answerable for what it does, and a run with no sponsor is a run
          # nobody is — which is why a principal cannot exist without one.
          principal: principal_pair(principal)
        )
    }
    |> then(fn params ->
      if revision.agent, do: Map.put(params, "agent", revision.agent), else: params
    end)
    |> then(fn params ->
      case repository_of(revision.source) do
        nil -> params
        repository -> Map.put(params, "repository", repository)
      end
    end)
  end

  # The trigger and when it fired; a run GitHub started names its issue instead, which is
  # what somebody scanning a list of sessions is looking for.
  defp title(trigger, %Run{event: %{"github" => %{}, "repository" => repo, "issue" => issue}})
       when is_binary(repo) and is_map(issue),
       do: "#{trigger.name} #{repo}##{issue["number"]}"

  defp title(trigger, run),
    do: "#{trigger.name} #{Calendar.strftime(run.fired_at, "%Y-%m-%d %H:%M")}"

  # A rerun's prompt quotes what the session ran, braces and all.
  defp unknown(%Run{kind: "rerun"}), do: :keep
  defp unknown(%Run{}), do: nil

  # A run that GitHub's webhook started is given its issue fenced as data, after the
  # template rendered without the issue's text (`GitHub.Issue.prompt/2`). Any other run,
  # a repository trigger's run by hand included, renders the template as it always has.
  defp prompt(revision, run, values) do
    if Issue.repository?(revision.source) and is_map(run.event["github"]),
      do: Issue.prompt(revision.prompt_template, values),
      else: Template.render(revision.prompt_template, values, unknown: unknown(run))
  end

  # The repository a trigger's source names is the one its sessions are created with, so
  # `session.create` checks it as it checks anybody's, and the session's pod clones it.
  defp repository_of(source) do
    case Issue.repository(source) do
      {owner, name} ->
        %{"owner" => owner, "name" => name}
        |> then(&if(source["ref"], do: Map.put(&1, "ref", source["ref"]), else: &1))

      nil ->
        nil
    end
  end

  # Through the public method, as the owner: the same path a person sharing a session
  # takes, so what a `notify` subject may do is exactly what a collaborator may.
  #
  # Not a subject whose person was removed after the revision was recorded: a removal
  # takes them off the trigger's list, but a run retried from a revision older than that
  # still names them, and the grant would go to whoever holds the subject next.
  defp let_in(user, session_id, subject) do
    params = %{"session_id" => session_id, "subject" => subject, "role" => "collaborator"}

    case Harness.call("session.grant", params, context(user)) do
      {:ok, _} ->
        :ok

      {:error, error} ->
        Logger.warning(
          "troupe plane: could not let #{subject} in to #{session_id}: #{error.message}"
        )
    end
  end

  defp principal_user(%{principal_id: principal_id}) do
    case Principals.fetch(principal_id) do
      nil ->
        {:error, Error.new(:forbidden, %{reason: "the trigger's principal is gone"})}

      principal ->
        case Principals.user_for(principal) do
          nil -> {:error, Error.new(:forbidden, %{reason: "the trigger's principal is disabled"})}
          user -> {:ok, user, principal}
        end
    end
  end

  # A principal acts on its sponsor's authority. Where the sponsor is gone the principal
  # is already disabled and never reaches here; where a row predates sponsors the
  # principal stands for itself, which is what it did before there was anybody else to
  # name.
  defp principal_pair(%{subject: subject, sponsor_subject: sponsor}) when is_binary(sponsor),
    do: Principal.of(sponsor, subject)

  defp principal_pair(%{subject: subject}), do: Principal.of(subject)

  defp context(user), do: %{user: user, platform_admin?: false}

  # -- runs -------------------------------------------------------------------

  @doc "A team's runs, newest first, optionally one trigger's."
  @spec runs(Team.t(), keyword()) :: [{Run.t(), Trigger.t(), Session.t() | nil}]
  def runs(%Team{} = team, opts \\ []) do
    query =
      from(r in Run,
        join: t in Trigger,
        on: t.id == r.trigger_id,
        left_join: s in Session,
        on: s.id == r.session_id,
        where: t.team_id == ^team.id,
        order_by: [desc: r.fired_at],
        limit: ^Keyword.get(opts, :limit, 50),
        preload: [:revision],
        select: {r, t, s}
      )

    query =
      case Keyword.get(opts, :trigger) do
        nil -> query
        name -> from([r, t] in query, where: t.name == ^name)
      end

    # The runs of the triggers a yes in one session made: what that session shows of them.
    query =
      case Keyword.get(opts, :from_session) do
        nil ->
          query

        session_id ->
          from([r, t] in query,
            join: m in Made,
            on: m.trigger_id == t.id,
            where: m.session_id == ^session_id
          )
      end

    Repo.all(query)
  end

  @doc """
  One trigger's runs, newest first, each with its session or `nil`: what its owner's card
  lists, from the runs' records.
  """
  @spec runs_of(Trigger.t(), pos_integer()) :: [{Run.t(), Session.t() | nil}]
  def runs_of(%Trigger{id: id}, limit) do
    Repo.all(
      from(r in Run,
        left_join: s in Session,
        on: s.id == r.session_id,
        where: r.trigger_id == ^id,
        order_by: [desc: r.fired_at],
        limit: ^limit,
        preload: [:revision],
        select: {r, s}
      )
    )
  end

  @doc "The session a yes in which made a trigger, or `nil` for one made elsewhere."
  @spec made_from(Trigger.t()) :: String.t() | nil
  def made_from(%Trigger{id: id}) do
    Repo.one(from(m in Made, where: m.trigger_id == ^id, select: m.session_id))
  end

  @doc """
  What a run is doing now, from its session while it is awake, and from its own record once
  it is not.

  The row records what the plane decided at firing, and how the run ended each time its
  session came to rest. While the session is awake its status says what the run is doing,
  which the worker keeps current: a run resumed after it ended is running again. Once the
  session is asleep, erased or put away, the record's outcome says how it ended, `done`
  for a run that did and `failed` for any other, so a run reads the same after the sweep
  erased its session. A run with no outcome recorded, from before the record kept one,
  reads its session as it always did.

  From the session: one that finished by budget is `done` — a trigger with `max_turns: 3`
  is *meant* to end that way — and `failed` is the session interrupted or ended for any
  other reason, or a turn the harness stopped: the failure guard's or a root that kept
  crashing, whose root is at rest and would otherwise read as running, or as never started
  once it is asleep.
  """
  @spec state_of(Run.t(), Session.t() | nil) :: String.t()
  def state_of(%Run{state: "skipped"}, _session), do: "skipped"
  def state_of(%Run{state: "failed"}, _session), do: "failed"
  def state_of(%Run{session_id: nil}, _session), do: "created"

  def state_of(%Run{outcome: outcome}, session)
      when is_binary(outcome) and (is_nil(session) or session.state not in ["active", "pending"]),
      do: if(outcome == "done", do: "done", else: "failed")

  def state_of(%Run{}, nil), do: "failed"
  def state_of(%Run{}, %Session{failed_reason: reason}) when is_binary(reason), do: "failed"

  def state_of(%Run{}, %Session{} = session) do
    case session.status do
      "waiting" ->
        "waiting"

      "interrupted" ->
        "failed"

      "done" ->
        if session.done_reason in [nil, "finished", "budget_exhausted"],
          do: "done",
          else: "failed"

      "idle" ->
        if session.state == "active", do: "running", else: "created"

      _busy ->
        "running"
    end
  end

  @doc """
  Tell a run's trigger's target that the run ended, if it named one.

  Synchronous, and the caller decides whether to wait: the control connection does not,
  because a pod reporting that a session finished should not be held up by somebody
  else's HTTP server.

  The target is read from the trigger **now**, not from the revision the run froze. Every
  other question about a run is answered by its revision on purpose — what it ran, as
  whom, under which terms — but a notification target is not a fact about the run. It is
  where somebody wants to be told today, and an administrator who moved their receiver
  because the old one is gone means the runs in flight too.

  How it ended is read from the session's row, which the report that ended it has just
  written: the run's state as a listing gives it (`done` or `failed`), and the reasons
  the worker gave — why the session finished, or why the harness stopped its last turn.
  The run's own record is written from the same row first (`record_end/2`).

  Where the trigger asks for it (`notify_on_end`, read now as the target is), the people
  the run let in are told as well, on their own clients: those its revision named in
  `notify`, since they are the ones who may open its session.
  """
  @spec announce(String.t(), map() | nil) :: :ok | {:error, String.t()}
  def announce(session_id, done_limit \\ nil) when is_binary(session_id) do
    with %Run{} = run <- Repo.get_by(Run, session_id: session_id),
         %Trigger{} = trigger <- Repo.get(Trigger, run.trigger_id) do
      session = Sessions.get(session_id)
      # The run's record first, so it says how the run ended before anybody is told.
      run = record_end(run, session, done_limit)

      outcome = %{
        "state" => state_of(run, session),
        "done_reason" => session && session.done_reason,
        # A run that failed with nothing said by its session, one whose prompt never ran,
        # says why from its record.
        "failed_reason" => failed_reason(run, session),
        "pull_request" => pull_request_url(session),
        "problems" => problems(run)
      }

      :ok = Notify.tell(trigger, told(run), told_outcome(trigger, run, outcome))
      Notify.deliver(trigger, run, outcome)
    else
      nil -> :ok
    end
  end

  defp failed_reason(_run, %Session{failed_reason: reason}) when is_binary(reason), do: reason

  defp failed_reason(%Run{outcome: "failed", reason: reason} = run, session),
    do: if(state_of(run, session) == "failed", do: reason)

  defp failed_reason(_run, _session), do: nil

  # The calls of a run that failed; a refused or stopped one is the gate, or somebody,
  # doing its work.
  defp problems(%Run{actions: actions}),
    do: Enum.reduce(actions || [], 0, &(&2 + (&1["failed"] || 0)))

  # The people a run let in, as its revision named them; nobody where it froze none.
  defp told(%Run{revision_id: nil}), do: []

  defp told(%Run{revision_id: id}) do
    case Repo.get(Revision, id) do
      %Revision{} = revision ->
        Enum.reject(revision.notify, &Identity.removed_owner(&1, revision.inserted_at))

      nil ->
        []
    end
  end

  # What a person's client says of it: which trigger, which session to open, how it ended.
  defp told_outcome(trigger, run, outcome) do
    Map.merge(outcome, %{
      "run_id" => run.id,
      "session_id" => run.session_id,
      "team" => team_name(trigger),
      "trigger" => trigger.name,
      "ended_at" => DateTime.to_iso8601(DateTime.utc_now())
    })
  end

  # The draft pull request the run's session opened, which is where a person reviews what
  # it did. A link, as the session's record keeps it: metadata, never its text.
  defp pull_request_url(%Session{github: %{"pull_request" => %{"url" => url}}})
       when is_binary(url),
       do: url

  defp pull_request_url(_session), do: nil

  # -- the run's record --------------------------------------------------------

  @doc """
  Write how a run ended on its record, from its session's row as the pod's report left it:
  `done`, `failed` or `interrupted`, the reason in a sentence where it did not end well,
  and when. A row that says the session has not ended leaves the record as it is.
  `done_limit` is the report's, the limit that ended the session and its size.
  """
  @spec record_end(Run.t(), Session.t() | nil, map() | nil) :: Run.t()
  def record_end(run, session, done_limit \\ nil)

  def record_end(%Run{} = run, %Session{} = session, done_limit) do
    case ending(session, done_limit) do
      nil -> run
      {outcome, reason} -> put_end(run, outcome, reason)
    end
  end

  def record_end(%Run{} = run, nil, _done_limit), do: run

  @doc """
  Write how a run ended when its session's root ended a turn, as the pod's `turn_ended`
  report says: `done` where the turn ended by itself, `failed` with the reason where the
  harness ended it. A subagent's rest (`waiting`) is no ending. A session that is no run's
  is left alone.
  """
  @spec turn_ended(String.t(), String.t() | nil) :: :ok
  def turn_ended(session_id, "waiting") when is_binary(session_id), do: :ok

  def turn_ended(session_id, reason) when is_binary(session_id) do
    case Repo.get_by(Run, session_id: session_id) do
      nil ->
        :ok

      %Run{} = run ->
        if is_binary(reason),
          do: put_end(run, "failed", stopped_turn(reason)),
          else: put_end(run, "done", nil)

        :ok
    end
  end

  @doc """
  Write how a run ended when a loop its root ran stopped, by the loop's reason: its goal
  met, its agent done, its rounds or one of its limits spent are `done`; its failures
  `failed`; stopped by somebody or its goal cleared `stopped`; cut off `interrupted`.
  """
  @spec loop_stopped(String.t(), String.t() | nil, map() | nil) :: :ok
  def loop_stopped(session_id, reason, done_limit \\ nil) when is_binary(session_id) do
    with %Run{} = run <- Repo.get_by(Run, session_id: session_id) do
      {outcome, why} = loop_ending(reason, done_limit)
      put_end(run, outcome, why)
    end

    :ok
  end

  defp loop_ending(reason, _done_limit) when reason in ["goal_complete", "agent_done"],
    do: {"done", nil}

  defp loop_ending("max_iterations", _done_limit),
    do: {"done", "its loop ran as many rounds as it may without meeting its goal"}

  defp loop_ending("budget", done_limit),
    do: {"done", "its loop stopped: " <> limit_sentence(done_limit)}

  defp loop_ending("failures", _done_limit),
    do: {"failed", "its loop stopped after its rounds failed too often"}

  defp loop_ending("interrupted", _done_limit),
    do: {"interrupted", "its loop was cut off before it ended"}

  defp loop_ending(reason, _done_limit), do: {"stopped", "its loop was stopped: #{reason}"}

  defp ending(%Session{failed_reason: reason}, _done_limit) when is_binary(reason),
    do: {"failed", stopped_turn(reason)}

  defp ending(%Session{status: "interrupted"}, _done_limit),
    do: {"interrupted", "its turn was cut off before it ended, and nothing started it again"}

  defp ending(%Session{status: "done", done_reason: reason}, _done_limit)
       when reason in [nil, "finished"],
       do: {"done", nil}

  defp ending(%Session{status: "done", done_reason: "budget_exhausted"}, done_limit),
    do: {"done", limit_sentence(done_limit)}

  defp ending(%Session{status: "done", done_reason: reason}, _done_limit),
    do: {"failed", "it ended: #{reason}"}

  defp ending(%Session{}, _done_limit), do: nil

  # The limit that ended a session and its size, as the pod said them. A pod that says
  # neither, or a limit this plane does not know, gets a sentence that names none.
  defp limit_sentence(%{"limit" => limit, "amount" => n}) when is_integer(n) and n > 0 do
    case limit do
      "max_turns" -> "it made the #{Words.count(n, "model call")} it may"
      "max_input_tokens" -> "it reached its #{Words.thousands(n)} input tokens"
      "max_output_tokens" -> "it reached its #{Words.thousands(n)} output tokens"
      "wall_clock" -> "it worked the #{Words.duration(n)} it may"
      "budget_micros" -> "it spent its budget of #{dollars(n)}"
      _unknown -> limit_sentence(nil)
    end
  end

  defp limit_sentence(_none), do: "it reached one of its session's limits"

  defp dollars(micros) when micros < 10_000, do: "under a cent"

  defp dollars(micros) do
    cents = div(micros + 5_000, 10_000)
    "$#{div(cents, 100)}.#{cents |> rem(100) |> Integer.to_string() |> String.pad_leading(2, "0")}"
  end

  # Why the harness stopped the root's turn, in a sentence the first session can show.
  defp stopped_turn("tool_failures"),
    do: "the harness stopped its turn after its tools failed too often in a row"

  defp stopped_turn("agent_failed"),
    do: "its agent crashed as often as it may be restarted, and its session stopped"

  defp stopped_turn(reason), do: "its turn was stopped: #{reason}"

  defp put_end(%Run{id: id} = run, outcome, reason) do
    now = DateTime.utc_now()
    reason = reason || unpublished(run, outcome)

    Repo.update_all(from(r in Run, where: r.id == ^id),
      set: [outcome: outcome, reason: reason, ended_at: now, updated_at: now]
    )

    %{run | outcome: outcome, reason: reason, ended_at: now}
  end

  # A rerun is for a new version of its report: one that ends well without one says so.
  defp unpublished(%Run{kind: "rerun", published_at: nil}, "done"), do: @unpublished
  defp unpublished(%Run{}, _outcome), do: nil

  @doc """
  Keep the calls a run's pod counted, the newest whole. Anything but a list of rows as the
  pod counts them is ignored, and so is a session that is no run's.
  """
  @spec record_actions(term(), term()) :: :ok
  def record_actions(session_id, actions) when is_binary(session_id) and is_list(actions) do
    if length(actions) <= @max_action_rows and Enum.all?(actions, &action_row?/1) do
      rows = Enum.map(actions, &Map.take(&1, ["server", "tool" | @action_counts]))

      Repo.update_all(from(r in Run, where: r.session_id == ^session_id),
        set: [actions: rows, updated_at: DateTime.utc_now()]
      )
    end

    :ok
  end

  def record_actions(_session_id, _actions), do: :ok

  defp action_row?(%{"server" => server, "tool" => tool} = row)
       when (is_binary(server) or is_nil(server)) and is_binary(tool),
       do: Enum.all?(@action_counts, &(is_integer(row[&1]) and row[&1] >= 0))

  defp action_row?(_row), do: false

  @doc """
  End a run whose session went to sleep on its idle timer with its prompt never run, as
  `failed` with that said. A run that has an outcome already keeps it, and a later turn
  writes over this one. Answers whether it ended one.
  """
  @spec never_ran(String.t()) :: boolean()
  def never_ran(session_id) when is_binary(session_id) do
    case Repo.get_by(Run, session_id: session_id) do
      %Run{outcome: nil} = run ->
        put_end(run, "failed", @never_ran)
        true

      _other ->
        false
    end
  end

  @doc """
  Keep the finish a run's root reported on the run's record: the parts of a delegation's
  finish (summary, ran, passed, unverified, needs), each at most #{@finish_part_bytes} bytes,
  the parts cut named in `cut`. What the first session is handed when the person continues
  there, which works after the run's session is erased.

  Only a run's, and never a sensitive session's: its words stay in its log, whose key the
  plane cannot read. Anything else, or a report with no part in it, is ignored.
  """
  @spec record_finish(term(), term()) :: :ok
  def record_finish(session_id, %{} = finish) when is_binary(session_id) do
    with %Run{id: id} <- Repo.get_by(Run, session_id: session_id),
         %Session{sensitive_at: nil} <- Sessions.get(session_id),
         %{} = parts <- finish_parts(finish) do
      Repo.update_all(from(r in Run, where: r.id == ^id),
        set: [finish: parts, updated_at: DateTime.utc_now()]
      )
    end

    :ok
  end

  def record_finish(_session_id, _finish), do: :ok

  defp finish_parts(finish) do
    kept =
      for part <- Run.finish_parts(), is_binary(finish[part]), into: %{} do
        {part, finish[part]}
      end

    cut = for {part, text} <- kept, byte_size(text) > @finish_part_bytes, do: part

    case kept do
      empty when map_size(empty) == 0 ->
        nil

      kept ->
        kept
        |> Map.new(fn {part, text} -> {part, Text.cut(text, @finish_part_bytes)} end)
        |> then(&if(cut == [], do: &1, else: Map.put(&1, "cut", Enum.sort(cut))))
    end
  end

  @doc """
  Keep on a run's record the artifact its session published, and the version, when the
  session publishes one: what a card shows a run published after the session is gone. A
  session that is no run's, or no session, is left alone.
  """
  @spec published(String.t() | nil, String.t(), pos_integer()) :: :ok
  def published(session_id, artifact_id, version)
      when is_binary(session_id) and is_binary(artifact_id) and is_integer(version) do
    now = DateTime.utc_now()

    Repo.update_all(from(r in Run, where: r.session_id == ^session_id),
      set: [artifact_id: artifact_id, artifact_version: version, published_at: now, updated_at: now]
    )

    # A version published after the run came to rest takes back that it published none.
    Repo.update_all(
      from(r in Run, where: r.session_id == ^session_id and r.reason == @unpublished),
      set: [reason: nil]
    )

    :ok
  end

  def published(_session_id, _artifact_id, _version), do: :ok

  @doc """
  End every run whose session no pod holds while it was working: a run with no outcome
  whose session is asleep, erased or put away with its root still thinking or acting, and
  nothing having written the session for `quiet_ms`. Nothing else would end it: its pod
  lost the session mid-turn, nobody reports back, and every card would show it running for
  good, and a trigger allowing one run at a time would fire no other.

  Asleep is `interrupted` ("the pod lost it"); erased or put away is `stopped`. Audited
  `trigger.run.end` and logged, as a run with no session ended by the scheduler is. A run
  waiting on a person, or one whose root came to rest, is not one of these. The fleet's
  sweep runs this, after the pass that puts to sleep a session counted as running on no
  pod. Answers the runs it ended.
  """
  @spec end_unheld(non_neg_integer(), DateTime.t()) :: [Run.t()]
  def end_unheld(quiet_ms, now \\ DateTime.utc_now()) do
    cutoff = DateTime.add(now, -quiet_ms, :millisecond)

    from(r in Run,
      join: s in Session,
      on: s.id == r.session_id,
      where:
        is_nil(r.outcome) and r.state == "created" and s.state not in ["active", "pending"] and
          s.status in ["thinking", "acting"] and s.updated_at < ^cutoff,
      preload: [trigger: :team],
      select: {r, s}
    )
    |> Repo.all()
    |> Enum.flat_map(fn {run, session} ->
      {outcome, reason} = unheld(session)

      {ended, _} =
        Repo.update_all(from(r in Run, where: r.id == ^run.id and is_nil(r.outcome)),
          set: [outcome: outcome, reason: reason, ended_at: now, updated_at: now]
        )

      if ended == 1, do: [said_unheld(%{run | outcome: outcome, reason: reason, ended_at: now})], else: []
    end)
  end

  defp unheld(%Session{state: state}) when state in ["erased", "erasure_pending"],
    do: {"stopped", "its session was erased before the run ended"}

  defp unheld(%Session{state: "read_only"}),
    do: {"stopped", "its session was put away before the run ended"}

  defp unheld(%Session{}),
    do: {"interrupted", "no pod held its session before the run ended: the pod lost it"}

  defp said_unheld(%Run{trigger: trigger} = run) do
    {:ok, _} =
      Audit.record(@sweeper, "trigger.run.end", "#{trigger.team.name}/#{trigger.name}", %{
        "run" => run.id,
        "outcome" => run.outcome,
        "reason" => run.reason
      })

    Logger.warning(
      "troupe plane: trigger #{trigger.name}'s run #{run.id} ended #{run.outcome}: #{run.reason}"
    )

    run
  end

  @doc """
  What the first session is handed about a run, when its person continues there: a note in
  the shape a delegation's finish has, written from the run's record alone so it reads the
  same after the run's session is erased. Which trigger and when it fired, how it ended and
  why, what it published, and the parts of its finish where its root reported one, each
  part `none` where it said nothing.
  """
  @spec note(Run.t(), Trigger.t()) :: String.t()
  def note(%Run{} = run, %Trigger{} = trigger) do
    head = [
      "A run of the trigger #{trigger.name}, fired #{DateTime.to_iso8601(run.fired_at)}" <>
        "#{if run.source, do: " by #{run.source}", else: ""}, " <>
        "#{ended_words(run)}.",
      published_words(run)
    ]

    parts =
      for part <- Run.finish_parts() do
        "#{part}: #{(run.finish || %{})[part] || "none"}"
      end

    (Enum.reject(head, &is_nil/1) ++ [""] ++ parts)
    |> Enum.join("\n")
  end

  defp ended_words(%Run{outcome: nil}), do: "and it has not ended"
  defp ended_words(%Run{outcome: outcome, reason: nil}), do: "ended #{outcome}"
  defp ended_words(%Run{outcome: outcome, reason: reason}), do: "ended #{outcome}: #{reason}"

  defp published_words(%Run{artifact_id: nil}), do: nil

  defp published_words(%Run{artifact_id: id, artifact_version: version}),
    do: "It published the artifact #{id}, version #{version}."

  @doc """
  Every enabled trigger on a GitHub repository, named `owner/name` as GitHub does, in any
  case: the ones a delivery from that repository may start.
  """
  @spec on_repository(String.t()) :: [Trigger.t()]
  def on_repository(full_name) when is_binary(full_name) do
    Repo.all(
      from(t in Trigger,
        where:
          t.enabled and fragment("?->>'kind'", t.source) == "webhook" and
            fragment("lower(?->>'repository')", t.source) == ^String.downcase(full_name),
        order_by: [t.team_id, t.name]
      )
    )
  end

  @doc """
  The run whose session this is, with its trigger, or `nil` for a session no trigger
  started.
  """
  @spec run_of(String.t()) :: {Run.t(), Trigger.t()} | nil
  def run_of(session_id) do
    Repo.one(
      from(r in Run,
        join: t in Trigger,
        on: t.id == r.trigger_id,
        where: r.session_id == ^session_id,
        preload: [:revision],
        limit: 1,
        select: {r, t}
      )
    )
  end

  @doc """
  The user a run acts as: its revision's principal, or why it cannot act. What a review
  that resumes a run's session acts as, as its first firing did.
  """
  @spec acting_user(Run.t()) :: {:ok, User.t()} | {:error, Error.t()}
  def acting_user(%Run{} = run) do
    with {:ok, user, _principal} <- principal_user(revision_of(run)), do: {:ok, user}
  end

  @doc "Mark the run behind a session reviewed, if there is one."
  @spec reviewed(String.t(), String.t()) :: :ok
  def reviewed(session_id, by) do
    Repo.update_all(
      from(r in Run, where: r.session_id == ^session_id and is_nil(r.reviewed_at)),
      set: [reviewed_by: by, reviewed_at: DateTime.utc_now()]
    )

    :ok
  end

  # -- rendering --------------------------------------------------------------

  @doc "What `trigger.fire` answers: the run, and where the session is."
  @spec fired_json(fired()) :: map()
  def fired_json(%{run: run, revision: revision, session: session, endpoint: endpoint}) do
    %{"run" => run_json(%{run | revision: revision}, session)}
    |> Map.merge(endpoint || %{})
    |> Map.put("session_id", session && session.id)
    |> Map.put("state", state_of(run, session))
  end

  @doc """
  A run as a listing shows it.

  `revision` and `revision_hash` are the question a person reviewing a bad run actually
  has — *which wording produced this* — and they answer it without a join the caller has
  to remember, which is why `runs/2` preloads rather than leaving it to each caller.
  """
  @spec run_json(Run.t(), Session.t() | nil) :: map()
  def run_json(%Run{} = run, session) do
    %{
      "id" => run.id,
      "trigger_id" => run.trigger_id,
      "revision_id" => run.revision_id,
      "revision" => revision_number(run),
      "revision_hash" => revision_hash(run),
      "idempotency_key" => run.idempotency_key,
      "session_id" => run.session_id,
      "fired_at" => DateTime.to_iso8601(run.fired_at),
      "fired_by" => run.fired_by,
      "source" => run.source,
      "event" => run.event,
      "payload_digest" => run.payload_digest,
      "state" => state_of(run, session),
      # Why a skipped run started nothing, the cap that said no; or why one that ran did not
      # end well, in a sentence.
      "reason" => run.reason,
      "status" => session && session.status,
      "done_reason" => session && session.done_reason,
      "failed_reason" => session && session.failed_reason,
      "pending_approvals" => session && session.pending_approvals,
      "pending_questions" => session && session.pending_questions,
      "cost_micros" => session && session.cost_micros,
      # The repository a run on one worked in, and the issue that started it, where GitHub
      # did: what the Runs screen lists a run by.
      "repository" => run_repository(run),
      "issue" => run_issue(run.event),
      # The branch, last commit and draft pull request the run's session left on GitHub.
      "github" => session && session.github,
      "reviewed_by" => run.reviewed_by,
      "reviewed_at" => run.reviewed_at && DateTime.to_iso8601(run.reviewed_at),
      # Whether its session is gone, which a link to it says rather than leading nowhere.
      "session_erased" => erased?(run, session),
      # `rerun` or `prompt` (null on a run from before), and the session and archive a
      # rerun's run started on a copy of.
      "kind" => run.kind,
      "started_from" => from_of(run.started_from_session_id, run.started_from_seq)
    }
    |> Map.merge(record_json(run))
    |> Map.merge(counted_json(run))
  end

  # The calls it made by server and tool, and how many of them failed.
  defp counted_json(%Run{} = run), do: %{"actions" => run.actions || [], "problems" => problems(run)}

  defp from_of(nil, _seq), do: nil
  defp from_of(session, seq), do: %{"session_id" => session, "seq" => seq}

  defp kind_of(true), do: "rerun"
  defp kind_of(false), do: "prompt"

  # How it ended, from the run's own record, which outlives its session: the outcome in a
  # word, when, and what it published last.
  defp record_json(%Run{} = run) do
    %{
      "outcome" => run.outcome,
      "ended_at" => iso(run.ended_at),
      "artifact_id" => run.artifact_id,
      "artifact_version" => run.artifact_version,
      "published_at" => iso(run.published_at)
    }
  end

  defp iso(nil), do: nil
  defp iso(%DateTime{} = at), do: DateTime.to_iso8601(at)

  defp erased?(%Run{session_id: nil}, _session), do: false
  defp erased?(%Run{}, nil), do: true
  defp erased?(%Run{}, %Session{state: state}), do: state in ["erased", "erasure_pending"]

  defp run_repository(%Run{event: %{"github" => %{}, "repository" => repository}})
       when is_binary(repository),
       do: repository

  defp run_repository(%Run{revision: %Revision{source: source}}) do
    case Issue.repository(source) do
      {owner, name} -> "#{owner}/#{name}"
      nil -> nil
    end
  end

  defp run_repository(%Run{}), do: nil

  defp run_issue(%{"github" => %{}, "issue" => %{} = issue}),
    do: Map.take(issue, ["number", "url", "title"])

  defp run_issue(_event), do: nil

  defp revision_number(%Run{revision: %Revision{revision: number}}), do: number
  defp revision_number(%Run{}), do: nil

  defp revision_hash(%Run{revision: %Revision{hash: hash}}), do: hash
  defp revision_hash(%Run{}), do: nil

  @doc """
  A trigger as a listing shows it, with the revision its next firing would use.

  `revision` is resolved rather than stored on the row: it is a function of the document
  and making it a column would be a second copy of a fact the hash already decides.
  """
  @spec trigger_json(Trigger.t()) :: map()
  def trigger_json(%Trigger{} = trigger) do
    principal = Principals.fetch(trigger.principal_id)
    {:ok, revision} = revise(trigger)

    %{
      "revision" => Revision.json(revision),
      "id" => trigger.id,
      "team" => team_name(trigger),
      "name" => trigger.name,
      "principal" => principal && principal.subject,
      # The person whose own trigger it is, where it runs as their own sponsored principal
      # and is so theirs to switch off and remove; null for any other.
      "own_by" => own_by(principal, team_name(trigger)),
      # A rerun of a session, or a prompt on a schedule, and where a rerun's next run starts.
      "kind" => kind_of(Chain.made?(trigger)),
      "starts_from" =>
        with({session, seq} <- Chain.head(trigger), do: from_of(session, seq)),
      "profile" => trigger.profile,
      "agent" => trigger.agent,
      "enabled" => trigger.enabled,
      "source" => trigger.source,
      "prompt_template" => trigger.prompt_template,
      "terms" => trigger.terms,
      "visibility" => trigger.visibility,
      "lifespan" => trigger.lifespan,
      # The session a yes in which made it, or null for one made elsewhere: where its runs
      # are shown and a follow-up on one is continued.
      "made_from_session" => made_from(trigger),
      "review" => trigger.review,
      "notify" => trigger.notify,
      "notify_url" => trigger.notify_url,
      "notify_on_end" => trigger.notify_on_end,
      "concurrency" => trigger.concurrency,
      # Whether there is a key and when it was last minted, never the key. A listing that
      # carried it would put a credential in every console, every audit row that quotes a
      # listing, and every log line that logged a response. A key a trigger that takes none
      # still holds opens nothing, and is no key.
      "has_key" => keyed?(trigger) and is_binary(trigger.key_hash),
      "key_rotated_at" => trigger.key_rotated_at && DateTime.to_iso8601(trigger.key_rotated_at),
      "key_rotated_by" => trigger.key_rotated_by,
      # The sender's signature it checks beside the key, by scheme and header, never the
      # secret, which is in transit and nowhere a listing could carry it.
      "has_signature" => not is_nil(signature(trigger)),
      "signature" => signature_json(trigger),
      "last_fired_at" => trigger.last_fired_at && DateTime.to_iso8601(trigger.last_fired_at),
      "created_by" => trigger.created_by,
      "updated_at" => trigger.updated_at && DateTime.to_iso8601(trigger.updated_at),
      # In direct mode, the resource an administrator copied it from and its generation
      # then; null for a row nobody copied.
      "copied_from" => trigger.copied_from,
      "copied_generation" => trigger.copied_generation
    }
  end

  defp signature_json(trigger) do
    case signature(trigger) do
      nil ->
        nil

      %{scheme: scheme, header: header} ->
        %{
          "scheme" => scheme,
          "header" => header,
          "rotated_at" => DateTime.to_iso8601(trigger.signature_rotated_at),
          "rotated_by" => trigger.signature_rotated_by
        }
    end
  end

  defp own_by(%{subject: subject, sponsor_subject: sponsor}, team)
       when is_binary(sponsor) and is_binary(team) do
    if subject == Proposals.own_subject(team, sponsor), do: sponsor
  end

  defp own_by(_principal, _team), do: nil

  # -- checks -----------------------------------------------------------------

  defp principal_id(team, attrs, existing) do
    case attrs["principal"] || attrs["principal_id"] do
      nil when not is_nil(existing) ->
        {:ok, existing.principal_id}

      nil ->
        {:error, Error.new(:invalid_params, %{missing: "principal"})}

      subject when is_binary(subject) ->
        case Principals.get(subject) || Principals.fetch(subject) do
          %{team_id: team_id, id: id} when team_id == team.id -> {:ok, id}
          _ -> {:error, Error.new(:not_found, %{principal: subject, team: team.name})}
        end

      other ->
        {:error, Error.new(:invalid_params, %{principal: other})}
    end
  end

  defp check_terms(nil), do: :ok

  defp check_terms(%{} = terms) do
    case Map.keys(terms) -- @term_keys do
      [] ->
        case allow_problem(terms["allow"]) do
          nil -> :ok
          reason -> {:error, Error.new(:invalid_params, %{field: "terms.allow", reason: reason})}
        end

      unknown ->
        reason = "terms takes #{Enum.join(@term_keys, ", ")}"
        {:error, Error.new(:invalid_params, %{reason: reason, unknown: unknown})}
    end
  end

  defp check_terms(_other) do
    {:error, Error.new(:invalid_params, %{reason: "terms is an object"})}
  end

  defp check_source(source) do
    if source in Run.sources(),
      do: :ok,
      else:
        {:error,
         Error.new(:invalid_params, %{field: "source", source: source, one_of: Run.sources()})}
  end

  defp check_event(event) do
    if byte_size(Jason.encode!(event)) <= @max_event_bytes,
      do: :ok,
      else: {:error, Error.new(:payload_too_large, %{field: "event", limit: @max_event_bytes})}
  end

  defp duplicate_key?(changeset) do
    Enum.any?(changeset.errors, fn {field, {_message, opts}} ->
      field == :idempotency_key and opts[:constraint] == :unique
    end)
  end

  defp team_name(%{team_id: team_id}) do
    case Identity.fetch_team(team_id) do
      nil -> nil
      team -> team.name
    end
  end
end
