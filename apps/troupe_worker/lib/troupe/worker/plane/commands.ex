defmodule Troupe.Worker.Plane.Commands do
  @moduledoc """
  What the plane may tell a worker to do.

  A short list on purpose. The plane decides *where* a session runs and *when* it should
  stop running here; it never reads what the session contains. It hands an unattended
  session two kinds of input and nothing more: the first prompt, in `session.activate`,
  and a review on the draft pull request a run opened, in `session.input`, each bounded.

  Every one of these is idempotent. The plane retries on a reconnect without knowing
  whether the first attempt landed, so activating a session that is already up is a
  lookup and putting a dormant session to sleep is a no-op.
  """

  alias Troupe.ObjectStore
  alias Troupe.Protocol.Error
  alias Troupe.Protocol.Event
  alias Troupe.Protocol.Lifespan
  alias Troupe.Protocol.SessionId
  alias Troupe.Session.Log
  alias Troupe.Session.{Proposals, Sensitive}
  alias Troupe.Sessions.Fork
  alias Troupe.Sessions.Sealer
  alias Troupe.Sessions.Storage
  alias Troupe.Worker.Auth
  alias Troupe.Worker.Bundles
  alias Troupe.Worker.Drain
  alias Troupe.Worker.MCP
  alias Troupe.Worker.MCPProbe
  alias Troupe.Worker.Plane.Link
  alias Troupe.Worker.Session.{Manager, Reader, Repositories, Restore, Workspace}
  alias Troupe.Worker.Sessions

  require Logger

  @doc """
  Run one pushed method and give back a JSON-RPC result or error.

  `link:` is the link the push came in on, which a drain reports how far it has got down:
  the plane waits while it hears that.
  """
  @spec handle(String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def handle(method, params, opts \\ []) do
    case method do
      "drain" -> drain(params, Keyword.get(opts, :link, Link))
      _other -> dispatch(method, params)
    end
  rescue
    exception ->
      Logger.error("troupe worker: #{method} failed: #{Exception.message(exception)}")
      {:error, Error.new(:internal_error, %{reason: Exception.message(exception)})}
  end

  # The plane mints the epoch and the worker carries it unchanged. A worker that
  # invented one would be inventing the fence that protects the session from it.
  #
  # Besides identity, the push may carry what a session created by nobody in particular
  # needs to do its first turn alone: a `prompt` that becomes its first input, an
  # `agent` from the bundle, `terms` that cap it, and an `origin` that says what started
  # it. All optional, and a session a person opens carries none of them.
  defp dispatch("session.activate", params) do
    session_id = params["session_id"]

    with :ok <- shaped(session_id),
         :ok <- taking_work(session_id),
         {:ok, inherited} <- forked(params),
         {:ok, bundle} <- bundle_of(narrow(params, inherited)) do
      from_plane =
        Enum.reject(
          [
            team: params["team"],
            epoch: params["epoch"],
            owner_subject: params["owner_subject"],
            profile: params["profile"],
            bundle: bundle,
            agent: params["agent"],
            prompt: params["prompt"],
            terms: terms_of(params["terms"]) |> with_managed(params["managed"]),
            personal_tools: params["personal_tools"],
            # Whether the agent's file tools refuse a file changed since it read it.
            refuse_stale_writes: params["refuse_stale_writes"],
            # The worker profile's per-tool rules, each with the profile that wrote it.
            permission_rules: params["permission_rules"],
            # What makes the session sensitive and what a sensitive one is refused: the
            # profile's `spec.sensitive` in effect, with the profile's name.
            sensitive_rules: params["sensitive_rules"],
            # The plane's word that the session is sensitive already (`at`, `by`, `how`),
            # so the gate holds before the log is read; absent where it is not.
            sensitive: params["sensitive"],
            # The organisation's, the team's and the profile's memory documents, which the
            # session reads as instructions before every file.
            memory: params["memory"],
            # The GitHub repositories the session holds, each with its directory in the
            # workspace, which an activation clones where they are not there. Names, never
            # a credential: that the pod asks for.
            repositories: Repositories.of_activation(params),
            # The shared state of each artifact the session published, as the plane holds
            # it, which the wake lays into the workspace for the agent to read.
            artifact_states: params["artifact_states"],
            # How long the session rests with nothing to do before it sleeps: the team's
            # idle timeout, as clients are told it. None, and the pod keeps its own.
            dormant_after_ms: idle_ms(params["idle_timeout_seconds"]),
            origin: params["origin"],
            # How long it lasts, which a new session's `session_created` records.
            lifespan: params["lifespan"],
            usage_seq: params["usage_seq"]
          ],
          &match?({_key, nil}, &1)
        )

      case Sessions.activate(session_id, Keyword.merge(defaults(), from_plane)) do
        {:ok, summary} ->
          # A session already up here keeps the configuration it started with, but for
          # the organisation's memory, which it reads from its next turn.
          :ok = give_memory(session_id, params["memory"])
          {:ok, %{"session_id" => session_id, "epoch" => summary.epoch, "activated" => true}}

        {:error, {:stale_epoch, stored, ours}} ->
          {:error, Error.new(:conflict, %{reason: "stale epoch", stored: stored, offered: ours})}

        {:error, reason} ->
          {:error, activation_error(reason)}
      end
    end
  end

  defp dispatch("session.dormant", params) do
    case Sessions.dormant(params["session_id"]) do
      {:ok, result} ->
        {:ok, %{"session_id" => params["session_id"], "last_seq" => result.sealed_through}}

      {:error, :not_active} ->
        # Already asleep. The plane asked twice, which it is entitled to do.
        {:ok, %{"session_id" => params["session_id"], "already_dormant" => true}}

      {:error, reason} ->
        {:error, Error.new(:internal_error, %{reason: inspect(reason)})}
    end
  end

  # Reading, which is deliberately not activating. A session that woke up because
  # somebody looked at it would never stay dormant.
  defp dispatch("session.read", params) do
    options =
      Enum.reject(
        [
          team: params["team"],
          epoch: params["epoch"],
          owner_subject: params["owner_subject"],
          # Its latest checkpoint, so the reader restores from that segment on.
          checkpoint_seq: params["checkpoint_seq"]
        ],
        &match?({_key, nil}, &1)
      )

    case Reader.open(params["session_id"], Keyword.merge(defaults(), options)) do
      {:ok, info} ->
        {:ok,
         %{
           "session_id" => params["session_id"],
           "source" => to_string(info.source),
           "last_seq" => Map.get(info, :last_seq, 0),
           "head_hash" => Map.get(info, :head_hash),
           "agents" => info.agents
         }}

      # Said in the pod's log as well: the plane hands the client an endpoint whatever
      # this answers, so the log is where an operator finds it.
      {:error, reason} ->
        Logger.error("troupe worker: could not read #{params["session_id"]}: #{inspect(reason)}")

        {:error,
         unreachable_error(reason) || Error.new(:internal_error, %{reason: inspect(reason)})}
    end
  end

  # The session's next input, from what an unattended run is answering: a review on the
  # draft pull request it opened. With the first prompt `session.activate` carries, the
  # only session content the plane ever pushes, and bounded as that is. Taken only by a
  # session up on this pod at the plane's epoch, which the plane has just woken; the id is
  # the input's own, so the log says which delivery it came from.
  defp dispatch("session.input", params) do
    session_id = params["session_id"]

    with :ok <- shaped(session_id),
         {:ok, id, text} <- input_of(params["input"]),
         {:ok, _tree} <- running_at(session_id, params["epoch"]) do
      case Troupe.send_input(session_id, text, :user, actor_of(params["actor"]), command_id: id) do
        :ok ->
          {:ok, %{"session_id" => session_id, "input" => id, "queued" => true}}

        {:error, :no_session} ->
          {:error, Error.new(:not_found, %{reason: "the session is not up here"})}
      end
    end
  end

  # The session's configuration raised by its owner to its channel's current bundle version
  # while it runs here. Its tree is started again on this pod over its own log and workspace,
  # with the new pin and what the plane read again with it (entitlements, the agents rule,
  # per-tool rules, memory): at once when its agents are at rest, `restarted`; otherwise the
  # raise is kept for the root's next rest, `pending` with the status it is in. Never the
  # sleep-and-wake path, which would cut a turn and might move the session to another pod.
  # A repository the session's owner attached, cloned into its own directory of the running
  # session's workspace, or one they took off, deleted with its tokens: without a restart,
  # the root told either way (`Troupe.Worker.Session.Repositories`). A clone that fails is
  # refused with git's reason, the token taken out; a repository with a push, a pull request
  # or a CI read going is refused as `busy`.
  defp dispatch("session.repository." <> verb, params) when verb in ["add", "remove"] do
    session_id = params["session_id"]

    with :ok <- shaped(session_id),
         {:ok, _tree} <- running_at(session_id, params["epoch"]),
         {:ok, manager} <- manager_of(session_id),
         {:ok, entry} <- repository_param(params["repository"]) do
      root = Manager.status(manager).workspace
      by = {params["by"], params["by_name"]}

      case verb do
        "add" -> attached(Repositories.attach(session_id, root, entry, by), session_id, entry)
        "remove" -> detached(Repositories.detach(session_id, root, entry, by), session_id, entry)
      end
    end
  end

  defp dispatch("session.restart", params) do
    session_id = params["session_id"]

    with :ok <- shaped(session_id),
         {:ok, _tree} <- running_at(session_id, params["epoch"]),
         {:ok, bundle} <- bundle_of(params),
         {:ok, manager} <- manager_of(session_id) do
      opts =
        Enum.reject(
          [
            bundle: bundle,
            agent: params["agent"],
            permission_rules: params["permission_rules"],
            memory: params["memory"]
          ],
          &match?({_key, nil}, &1)
        )

      case Manager.restart(manager, opts) do
        {:ok, :restarted} ->
          {:ok, %{"session_id" => session_id, "restarted" => true, "bundle_version" => bundle.version}}

        {:ok, {:pending, status}} ->
          {:ok, %{"session_id" => session_id, "pending" => true, "status" => status}}

        {:error, {:not_active, _status}} ->
          {:error, Error.new(:not_found, %{reason: "the session is not up on this pod"})}

        {:error, reason} ->
          {:error, activation_error(reason)}
      end
    end
  end

  # The organisation's memory documents a session reads, saved again on the plane while the
  # session runs here: the organisation's, its team's and its worker profile's chain, as an
  # activation carries them. Given to the session, whose agents read them at their next
  # turn and say what changed; never input, and nothing else of the session moves. Best
  # effort, as a share's news is: a session that is not up here reads them at its next
  # activation, which carries them anyway.
  defp dispatch("session.memory", params) do
    session_id = params["session_id"]

    with :ok <- shaped(session_id),
         {:ok, documents} <- memory_of(params["memory"]),
         {:ok, _tree} <- running_at(session_id, params["epoch"]) do
      {memory, _warnings} = Troupe.PlaneMemory.in_force(documents)

      case Troupe.Session.PlaneMemory.put(session_id, memory) do
        :ok -> {:ok, %{"session_id" => session_id, "memory" => length(memory.documents)}}
        {:error, :no_session} -> {:error, Error.new(:not_found, %{reason: "the session is not up here"})}
      end
    end
  end

  # An administrator accepted or declined what an agent of a session here proposed for a
  # team's or the organisation's memory: the plane's sentence, a line in the session's log
  # once. Best effort, as a share's news is: a session not up here is told nothing, and its
  # person's app shows the decision anyway.
  defp dispatch("memory.proposal.decided", params) do
    session_id = params["session_id"]

    with :ok <- shaped(session_id),
         {proposal, message} when is_binary(proposal) and is_binary(message) <- {params["proposal"], params["message"]},
         {:ok, _tree} <- running_at(session_id, params["epoch"]),
         :ok <- Troupe.UserMemory.decided(session_id, proposal, message) do
      {:ok, %{"session_id" => session_id, "recorded" => true}}
    else
      {:error, :not_running} -> {:error, Error.new(:not_found, %{reason: "the session is not up here"})}
      {:error, _error} = refused -> refused
      _unshaped -> {:error, Error.new(:invalid_params, %{reason: "proposal and message are text"})}
    end
  end

  defp dispatch("session.fence", params) do
    :ok = Sessions.fence(params["session_id"], params["epoch"])
    {:ok, %{"session_id" => params["session_id"], "fenced" => true}}
  end

  defp dispatch("session.index", _params) do
    {:ok, %{"sessions" => index()}}
  end

  # Rotation. Every version the plane holds, not only the newest: a token minted moments
  # before a rotation carries the old `kid` and stays good until it expires.
  defp dispatch("jwks.updated", params) do
    with_auth(fn server ->
      Auth.put_jwks(server, params["jwks"] || %{"keys" => []})
      {:ok, %{"keys" => length(get_in(params, ["jwks", "keys"]) || [])}}
    end)
  end

  # Applied to connections that are already open, which is the whole point of pushing
  # them: a revoked collaborator holds a token that still verifies.
  defp dispatch("acl.changed", params) do
    changes = params["changes"] || []

    with_auth(fn server ->
      Enum.each(changes, fn change ->
        Auth.put_acl(server, change["session_id"], change["subject"], change["role"])
      end)

      {:ok, %{"applied" => length(changes)}}
    end)
  end

  # A capability over this session was minted or ended. The pod's part is the durable
  # event: the plane holds the row, checks it at redemption and mints the token, and none
  # of that is in a log anybody replays — so a session whose transcript did not say it had
  # been shared would be a transcript with the interesting part missing.
  #
  # Nothing here is a permission check. A redeemed share arrives at this pod as an ordinary
  # session token at an ordinary role, the same as every other way in, which is why there
  # is no share mirror beside the ACL one.
  #
  # Best effort, and deliberately: a dormant session has no tree to append to, and the
  # plane's row is the record until it wakes. Refusing the push would make revoking a link
  # depend on the session being awake, which is the opposite of what somebody revoking one
  # wants.
  defp dispatch("share.changed", params) do
    session_id = params["session_id"]
    share = params["share"] || %{}

    case Sessions.whereis(session_id) do
      nil ->
        {:ok, %{"session_id" => session_id, "recorded" => false, "reason" => "dormant"}}

      _tree ->
        {:ok, seq} = Log.append(session_id, [], params["type"], share_data(params["type"], share))
        {:ok, %{"session_id" => session_id, "recorded" => true, "seq" => seq}}
    end
  end

  # A person invited into this session by name, or the invitation taken back (#765). The
  # pod's part is the log's line, as for a share: the plane holds the row and has already
  # changed the ACL this pod's mirror was told of. Best effort, for the same reason: a
  # dormant session has no tree to append to.
  defp dispatch("invite.changed", params) do
    session_id = params["session_id"]
    type = params["type"]

    case {type, Sessions.whereis(session_id)} do
      {type, _tree} when type not in ["session_invited", "session_uninvited"] ->
        {:error, Error.new(:invalid_params, %{field: "type"})}

      {_type, nil} ->
        {:ok, %{"session_id" => session_id, "recorded" => false, "reason" => "dormant"}}

      {type, _tree} ->
        invite = params["invite"] || %{}

        data =
          %{"subject" => invite["subject"], "by" => invite["by"]}
          |> put_present("role", if(type == "session_invited", do: invite["role"]))
          |> put_present("display_name", invite["display_name"])
          |> put_present("by_name", invite["by_name"])

        {:ok, seq} = Log.append(session_id, [], type, data)
        {:ok, %{"session_id" => session_id, "recorded" => true, "seq" => seq}}
    end
  end

  # The session given to its team by its owner, or taken back. Who may open it is the
  # plane's, which has already told this pod's mirror the role each member now holds; the
  # pod's part is the log's line, so everybody attached hears it. Best effort, for the same
  # reason as an invitation's: a dormant session has no tree to append to.
  defp dispatch("visibility.changed", params) do
    session_id = params["session_id"]

    case {params["visibility"], Sessions.whereis(session_id)} do
      {visibility, _tree} when visibility not in ["team", "private"] ->
        {:error, Error.new(:invalid_params, %{field: "visibility"})}

      {_visibility, nil} ->
        {:ok, %{"session_id" => session_id, "recorded" => false, "reason" => "dormant"}}

      {visibility, _tree} ->
        data =
          %{"visibility" => visibility, "by" => params["by"]}
          |> put_present("by_name", params["by_name"])

        {:ok, seq} = Log.append(session_id, [], "session_visibility_changed", data)
        {:ok, %{"session_id" => session_id, "recorded" => true, "seq" => seq}}
    end
  end

  # How long the session lasts, changed by its owner at the plane, whose row is the word on
  # it and what its sweep reads. The pod's part is the log's line, so everybody attached
  # hears it and a checkpoint folds it; best effort, as the visibility's is.
  defp dispatch("lifespan.changed", params) do
    session_id = params["session_id"]

    case {Lifespan.word?(params["to"]), Sessions.whereis(session_id)} do
      {false, _tree} ->
        {:error, Error.new(:invalid_params, %{field: "to"})}

      {true, nil} ->
        {:ok, %{"session_id" => session_id, "recorded" => false, "reason" => "dormant"}}

      {true, _tree} ->
        data =
          %{"to" => params["to"], "actor" => params["actor"]}
          |> put_present("from", if(Lifespan.word?(params["from"]), do: params["from"]))

        {:ok, seq} = Log.append(session_id, [], "session_lifespan_changed", data)
        {:ok, %{"session_id" => session_id, "recorded" => true, "seq" => seq}}
    end
  end

  # A person marked the session sensitive at the plane, whose row is the word on it and what
  # an activation carries. A session up here is marked now, so its gate holds from its next
  # call and its log says it; a dormant one learns at its wake.
  defp dispatch("sensitive.changed", params) do
    session_id = params["session_id"]

    data =
      %{"how" => "person", "by" => params["by"], "at" => params["at"]}
      |> put_present("display_name", params["by_name"])

    case {is_binary(params["by"]) and is_binary(params["at"]), Sessions.whereis(session_id)} do
      {false, _tree} ->
        {:error, Error.new(:invalid_params, %{field: "by"})}

      {true, nil} ->
        {:ok, %{"session_id" => session_id, "recorded" => false, "reason" => "dormant"}}

      {true, _tree} ->
        case Sensitive.mark(session_id, data) do
          {:ok, mark} -> {:ok, %{"session_id" => session_id, "recorded" => true, "sensitive" => mark}}
          {:error, :no_session} -> {:ok, %{"session_id" => session_id, "recorded" => false, "reason" => "dormant"}}
        end
    end
  end

  # An open proposal of a session here, as its log holds it: what the plane makes on its
  # owner's yes, so the trigger is what the harness drafted from what the session did.
  defp dispatch("session.proposal.get", params) do
    session_id = params["session_id"]

    with :ok <- shaped(session_id),
         {:ok, _tree} <- running_at(session_id, params["epoch"]) do
      case Enum.find(Proposals.open(session_id), &(&1["id"] == params["id"])) do
        nil -> {:error, Error.new(:not_found, %{reason: "the session has no open proposal #{params["id"]}"})}
        proposal -> with_files(%{"session_id" => session_id, "proposal" => proposal}, proposal)
      end
    else
      {:error, _error} = refused -> refused
    end
  end

  # What the plane made on the owner's yes to a proposal of a session here: its line in the
  # log, `proposal_answered`, once, under the owner's name. Best effort, as a share's news
  # is: a session not up here keeps the proposal open, and the plane answered the owner.
  defp dispatch("session.proposal.decided", params) do
    session_id = params["session_id"]

    with :ok <- shaped(session_id),
         {:ok, _tree} <- running_at(session_id, params["epoch"]),
         "accepted" <- params["decision"] do
      yes = %{
        "result" => params["result"],
        "edited" => params["edited"],
        "by_name" => params["by_name"],
        "actor" => Event.Actor.user(params["by"], params["by_name"])
      }

      case Proposals.decided(session_id, params["id"], yes) do
        :ok -> {:ok, %{"session_id" => session_id, "recorded" => true}}
        {:error, reason} -> {:error, Error.new(:conflict, %{reason: reason})}
      end
    else
      {:error, _error} = refused -> refused
      _other -> {:error, Error.new(:invalid_params, %{reason: "the plane decides only a yes"})}
    end
  end

  # A comment written on an artifact this session published (#62). The pod's part is the
  # log's line, so whoever steers the session reads it beside the work and may ask the
  # agent to act on it; never input, since a comment is somebody else's words. Best
  # effort, as a share's news is: the artifact's thread on the plane is the record.
  defp dispatch("artifact.commented", params) do
    session_id = params["session_id"]

    with :ok <- shaped(session_id),
         %{"id" => id} = artifact when is_binary(id) <- params["artifact"],
         %{"body" => body} = comment when is_binary(body) <- params["comment"] do
      case running_at(session_id, params["epoch"]) do
        {:ok, _tree} ->
          data = %{
            "artifact" => Map.take(artifact, ["id", "title"]),
            "comment" => Map.take(comment, ["id", "author", "body", "created_at"])
          }

          {:ok, seq} = Log.append(session_id, [], "artifact_commented", data)
          {:ok, %{"session_id" => session_id, "recorded" => true, "seq" => seq}}

        _not_here ->
          {:ok, %{"session_id" => session_id, "recorded" => false, "reason" => "not running here"}}
      end
    else
      {:error, _} = error -> error
      _shape -> {:error, Error.new(:invalid_params, %{field: "artifact"})}
    end
  end

  # This pod's part of an erasure: the session's copy here and its objects. The key is the
  # plane's, which destroys it before it asks (Decision 811); this pod's credential may
  # destroy none (`Troupe.KMS.Policy.worker/2`), and once the key is gone nothing under the
  # prefix decrypts, so the deletion here is tidiness rather than the security property.
  defp dispatch("session.erase", params) do
    session_id = params["session_id"]

    # Anything still running for this session stops first, so nothing writes a new
    # segment behind the erasure.
    Sessions.fence(session_id, 1_000_000_000)

    # Carried out only when every version is gone. One the store kept is an error, so the
    # plane does not record this pod and the next pod to enrol is told again (Decision 804).
    case erase_objects(session_id) do
      {:ok, objects} ->
        {:ok,
         %{
           "session_id" => session_id,
           "objects_deleted" => objects,
           "pod" => System.get_env("HOSTNAME")
         }}

      {:error, {:not_deleted, %{deleted: deleted, left: left, reason: reason}}} ->
        {:error,
         Error.new(:unavailable, %{
           reason: inspect(reason),
           objects_deleted: deleted,
           objects_left: length(left)
         })}

      {:error, reason} ->
        {:error, Error.new(:unavailable, %{reason: inspect(reason)})}
    end
  end

  # A new config bundle. The pod fetches it by hash, checks it, writes it to disk and
  # re-discovers the MCP servers it names; running sessions keep the tools and the
  # definitions they started with, because a session's config is the version it was
  # pinned to at creation. A pod with no bundle registry — a test, a development
  # daemon — applies whatever servers the push still carries inline.
  defp dispatch("config.updated", params) do
    case Process.whereis(Bundles) do
      nil ->
        apply_inline_servers(params)

      bundles ->
        case Bundles.announce(bundles, params) do
          {:ok, applied} ->
            {:ok,
             %{
               "applied" => true,
               "bundle_hash" => applied.hash,
               "version" => applied.version,
               "tools" => applied.tools
             }}

          {:fallback, %{reason: reason, tools: tools}} ->
            {:ok,
             %{
               "applied" => false,
               "reason" => inspect(reason),
               "mcp_servers" => "inline",
               "tools" => tools
             }}

          {:error, reason} ->
            {:ok, %{"applied" => false, "reason" => inspect(reason)}}
        end
    end
  end

  # An administrator's test call of one of the profile's MCP tools, made from here, as the
  # profile, step by step (`admin.mcp.call`). About no session; nothing of it is kept.
  defp dispatch("mcp.probe", params), do: MCPProbe.run(params)

  defp dispatch("ping", _params), do: {:ok, %{"pong" => true}}

  defp dispatch(method, _params), do: {:error, Error.new(:method_not_found, %{method: method})}

  # What a pod does when it is going away: running turns finish, then everything it holds
  # goes to sleep in object storage. A session left behind would have to be rebuilt from
  # its last seal, losing whatever came after it. How far it has got goes to the plane as
  # it goes, before each session it puts to sleep, so a drain that takes longer than its
  # timeout is waited for rather than given up on.
  defp drain(params, link) do
    options =
      case params["timeout_ms"] do
        timeout when is_integer(timeout) -> [timeout_ms: timeout]
        _ -> []
      end

    progress = fn report -> Link.report(link, Map.put(report, "type", "drain.progress")) end
    {:ok, Drain.run([progress: progress] ++ options)}
  end

  # The plane generates every id it activates, in the one shape `SessionId` describes. The
  # id becomes a directory on this pod and a prefix in object storage, so one in any other
  # shape — a path, a pattern — is not the plane's, and is refused before either exists.
  defp shaped(session_id) do
    if SessionId.valid?(session_id),
      do: :ok,
      else:
        {:error, Error.new(:invalid_params, %{field: "session_id", reason: "not a session id"})}
  end

  # A draining pod takes no new session: one placed in the moments after the drain began
  # is in no list of what it puts to sleep, and would go down with the pod. One already
  # awake here is confirmed, as activation always is.
  defp taking_work(session_id) do
    if Drain.draining?() and Sessions.whereis(session_id) == nil,
      do:
        {:error,
         Error.new(:unavailable, %{
           reason: "draining",
           detail: "this pod is draining and takes no new session"
         })},
      else: :ok
  end

  # -- shares ------------------------------------------------------------------

  # The share's id and never its secret. The id is what a revocation names and what an
  # audit reads; the secret is a working credential, and a log outlives the session.
  defp share_data("share_revoked", share) do
    %{"id" => share["id"]}
    |> put_present("reason", share["reason"])
  end

  defp share_data(_created, share) do
    %{
      "id" => share["id"],
      "role" => share["role"],
      "expires_at" => share["expires_at"]
    }
    |> put_present("audience", share["audience"])
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  # A rerun starts on the session's files, so a yes to one names the archive that holds
  # them as they were when the card was made, stored now where there is none.
  defp with_files(answer, %{"id" => id, "draft" => %{"starts_from" => _}}) do
    session_id = answer["session_id"]

    with {:ok, seq} <- Proposals.made_at(session_id, id),
         manager when is_pid(manager) <- Sessions.whereis(session_id),
         {:ok, stored} <- Manager.keep(manager, seq) do
      {:ok, Map.put(answer, "workspace_seq", stored)}
    else
      _not_stored ->
        {:error,
         Error.new(:unavailable, %{reason: "the session's files could not be stored; try again"})}
    end
  end

  defp with_files(answer, _proposal), do: {:ok, answer}

  # -- forking -----------------------------------------------------------------

  # A child being activated for the first time, whose log is its parent's up to a point.
  #
  # Here rather than in a push of its own, because the copy has to happen before the tree
  # starts: a manager that restored an empty log would write a fresh `session_created` at
  # seq 1, and the copied chain would then be a second history arriving after the first.
  # One push also gives the whole thing one idempotency story — the plane retries
  # activation without knowing whether the first attempt landed, and a child that already
  # has segments is one that has already been forked.
  #
  # Returns the entitlement set the parent recorded, or `nil` where there is nothing to
  # inherit — which is also what a re-activation returns, because by then the narrowing
  # is in the child's own `session_created` and re-deriving it would mean opening the
  # parent again, possibly after it has been erased.
  defp forked(%{"fork" => %{"parent" => parent_id} = fork} = params) when is_binary(parent_id) do
    child_id = params["session_id"]
    opts = Keyword.merge(defaults(), child_opts(params))

    with {:ok, child} <- Restore.open_context(child_id, opts),
         {:ok, existing} <- segments(child) do
      if existing == [] do
        copy(child, fork, params)
      else
        Logger.debug("troupe worker: #{child_id} is already forked; activating")
        {:ok, nil}
      end
    else
      {:error, reason} -> {:error, fork_error(child_id, reason, inspect(reason))}
    end
  end

  defp forked(_params), do: {:ok, nil}

  defp copy(child, %{"reason" => "rerun"} = fork, params), do: copy_files(child, fork, params)
  defp copy(child, fork, params), do: copy_from_parent(child, fork, params)

  defp segments(child) do
    case Storage.list_segments(child.store, child.session_id) do
      {:error, reason} -> {:error, Restore.unreachable(child.store, reason)}
      listed -> listed
    end
  end

  # A rerun's run: the source's files and no log. It writes no `session_forked` and inherits
  # nothing; its own log starts with `session_created`.
  defp copy_files(child, fork, params) do
    with {:ok, parent} <- parent_context(fork, params),
         {:ok, {seq, _extension}} <- Fork.workspace(parent, child, fork["seq"]) do
      Logger.info("troupe worker: started #{child.session_id} on the files of #{parent.session_id}@#{seq}")
      {:ok, nil}
    else
      {:error, :no_workspace} ->
        reason = "the session this run starts from has no stored files"
        {:error, fork_error(child.session_id, :no_workspace, reason)}

      {:error, reason} ->
        reason = Restore.unreachable(child.store, reason)
        {:error, fork_error(child.session_id, reason, "could not copy the files: #{inspect(reason)}")}
    end
  end

  defp parent_context(fork, params) do
    parent_id = fork["parent"]

    parent_opts =
      Keyword.merge(defaults(), team: fork["parent_team"] || params["team"], session_id: parent_id)

    Restore.open_context(parent_id, parent_opts)
  end

  defp copy_from_parent(child, fork, params) do
    parent_id = fork["parent"]

    with {:ok, parent} <- parent_context(fork, params),
         {:ok, result} <-
           Fork.copy(parent, child,
             seq: fork["seq"],
             reason: fork["reason"] || "attempt",
             actor: actor_of(fork["actor"])
           ) do
      Logger.info(
        "troupe worker: forked #{parent_id}@#{result.parent_seq} into #{child.session_id}"
      )

      report_fork(child.session_id, result)
      {:ok, result.entitlements}
    else
      {:error, reason} ->
        reason = Restore.unreachable(child.store, reason)
        {:error, fork_error(child.session_id, reason, "fork failed: #{inspect(reason)}")}
    end
  end

  # A fork is the first half of an activation, and a store or a key manager it cannot
  # reach is named as the activation would name it, in the pod's log and in the answer
  # the plane relays. Anything else keeps its wording.
  defp fork_error(session_id, reason, wording) do
    Logger.error("troupe worker: could not fork into #{session_id}: #{inspect(reason)}")
    unreachable_error(reason) || Error.new(:internal_error, %{reason: wording})
  end

  # The rule itself is `Troupe.Sessions.Fork.narrow/2`, beside the fork it is about. This is
  # only where it is applied: on the way in, once, before anything reads the set.
  defp narrow(params, nil), do: params

  defp narrow(params, inherited) when is_map(inherited) do
    Map.put(params, "entitlements", Fork.narrow(params["entitlements"], inherited))
  end

  defp child_opts(params) do
    Enum.reject(
      [
        session_id: params["session_id"],
        team: params["team"],
        epoch: params["epoch"],
        owner_subject: params["owner_subject"],
        profile: params["profile"]
      ],
      &match?({_key, nil}, &1)
    )
  end

  # The same bound as a first prompt's.
  @max_input_bytes 65_536

  defp input_of(%{"id" => id, "text" => text})
       when is_binary(id) and byte_size(id) in 1..128 and is_binary(text) and text != "" and
              byte_size(text) <= @max_input_bytes,
       do: {:ok, id, text}

  defp input_of(_input),
    do:
      {:error,
       Error.new(:invalid_params, %{
         field: "input",
         reason: "an input is {id, text}, the text at most #{@max_input_bytes} bytes"
       })}

  defp give_memory(session_id, documents) when is_list(documents) do
    {memory, _warnings} = Troupe.PlaneMemory.in_force(documents)

    case Troupe.Session.PlaneMemory.put(session_id, memory) do
      :ok -> :ok
      {:error, :no_session} -> :ok
    end
  end

  defp give_memory(_session_id, _none), do: :ok

  defp memory_of(documents) when is_list(documents), do: {:ok, documents}

  defp memory_of(_other),
    do: {:error, Error.new(:invalid_params, %{field: "memory", reason: "memory is a list of documents"})}

  # Up here, and at the epoch the plane names: a pod the session has since moved on from
  # takes nothing for it.
  # A repository as the plane names one to a pod: its owner, its name, and the directory
  # the plane chose for it, `<owner>/<name>` or the root, and never one that climbs out.
  defp repository_param(%{"owner" => owner, "name" => name, "path" => path} = entry)
       when is_binary(owner) and is_binary(name) and is_binary(path) do
    if path == "." or path == "#{owner}/#{name}",
      do: {:ok, entry},
      else: {:error, Error.new(:invalid_params, %{reason: "a repository's path is owner/name"})}
  end

  defp repository_param(_other),
    do: {:error, Error.new(:invalid_params, %{reason: "a repository is {owner, name, ref, path}"})}

  defp attached(:ok, session_id, entry),
    do: {:ok, %{"session_id" => session_id, "cloned" => true, "path" => entry["path"]}}

  defp attached({:error, reason}, _session_id, _entry),
    do: {:error, Error.new(:unavailable, %{reason: reason})}

  defp detached(:ok, session_id, entry),
    do: {:ok, %{"session_id" => session_id, "removed" => true, "path" => entry["path"]}}

  defp detached({:error, :busy}, _session_id, entry),
    do:
      {:error,
       Error.new(:conflict, %{
         reason: "busy",
         detail:
           "#{entry["owner"]}/#{entry["name"]} has a push, a pull request or a CI read going; " <>
             "take it off when that is done"
       })}

  defp running_at(session_id, epoch) do
    with {:ok, tree} <- not_found(Sessions.running(session_id)),
         :ok <- same_epoch(session_id, epoch) do
      {:ok, tree}
    end
  end

  defp manager_of(session_id) do
    case Sessions.whereis(session_id) do
      nil -> {:error, Error.new(:not_found, %{reason: "the session is not up on this pod"})}
      manager -> {:ok, manager}
    end
  end

  defp not_found({:ok, tree}), do: {:ok, tree}

  defp not_found({:error, :not_found}),
    do: {:error, Error.new(:not_found, %{reason: "the session is not up on this pod"})}

  defp same_epoch(session_id, epoch) when is_integer(epoch) do
    case Sessions.epoch(session_id) do
      ^epoch ->
        :ok

      nil ->
        :ok

      held ->
        {:error, Error.new(:conflict, %{reason: "stale epoch", stored: held, offered: epoch})}
    end
  end

  defp same_epoch(_session_id, _epoch),
    do:
      {:error, Error.new(:invalid_params, %{field: "epoch", reason: "an input names the epoch"})}

  defp actor_of(nil), do: nil
  defp actor_of(%{} = json), do: Event.Actor.from_json(json)
  defp actor_of(_other), do: nil

  # The plane learns the child's head the same way it learns any other: a seal report. A
  # fork that reported through a channel of its own would be a second way for the row's
  # `last_seq` to move, and one of the two would eventually be wrong.
  defp report_fork(session_id, result) do
    case Process.whereis(Link) do
      nil ->
        :ok

      _link ->
        Link.report(%{
          "type" => "session.sealed",
          "session_id" => session_id,
          "epoch" => result.segment.epoch,
          "last_seq" => result.last_seq,
          "head_hash" => result.head_hash,
          "object_bytes" => result.segment.bytes || 0,
          "segment" => result.segment.key
        })
    end
  end

  @doc """
  What this pod is holding, as metadata.

  Sequence numbers, hashes and byte counts. This is the whole of what the plane knows
  about a session's contents, and it is the reason `troupe admin index rebuild` can
  work from object storage without a key.
  """
  @spec index() :: [map()]
  def index do
    Enum.flat_map(Sessions.active_ids(), fn session_id ->
      case Sessions.whereis(session_id) do
        nil -> []
        pid -> [entry(session_id, pid)]
      end
    end)
  end

  defp entry(session_id, pid) do
    status = Manager.status(pid)

    sealed =
      case status.sealer && Sealer.status(status.sealer) do
        %{} = sealed -> sealed
        _ -> %{sealed_through: 0, head_hash: nil, object_bytes: 0}
      end

    %{
      "id" => session_id,
      "epoch" => status.epoch,
      "last_seq" => sealed.sealed_through,
      "head_hash" => sealed.head_hash,
      "object_bytes" => sealed.object_bytes,
      "workspace_bytes" => Workspace.size(status.workspace || "")
    }
  end

  # What the pod knows about itself and the plane does not: where its object store is,
  # where its state directory is, which key store to ask. Set once at boot; the plane
  # supplies only the session's identity and its epoch.
  defp defaults do
    :troupe_worker
    |> Application.get_env(:session_defaults, [])
    |> Keyword.put_new_lazy(:report, &reporter/0)
  end

  defp erase_objects(session_id) do
    store = Keyword.get_lazy(defaults(), :store, &ObjectStore.from_env/0)

    with {:error, reason} = error <- Storage.erase(store, session_id) do
      Logger.error(
        "troupe worker: could not erase objects for #{session_id}: #{describe(reason)}"
      )

      error
    end
  end

  defp describe({:not_deleted, %{deleted: deleted, left: left, reason: reason}}),
    do: "#{deleted} deleted, #{length(left)} left: #{inspect(reason)}"

  defp describe(reason), do: inspect(reason)

  defp apply_inline_servers(params) do
    servers = params["mcp_servers"] || []

    case Process.whereis(MCP) do
      nil ->
        {:ok, %{"applied" => false, "reason" => "no MCP registry on this pod"}}

      pid ->
        {:ok, names} = MCP.put_servers(pid, servers)
        {:ok, %{"applied" => true, "bundle_hash" => params["bundle_hash"], "tools" => names}}
    end
  end

  # What the plane says this session should run on, whether that is a change from what
  # it was pinned to, and where on this pod it lives. A version this pod has never
  # materialised is fetched now, before the tree starts, because the definitions and
  # skills the session runs under come from that directory. A pod with no bundle
  # registry runs the session on built-ins alone, which is what it did before bundles
  # had content.
  # The entitlement set rides on the bundle pin rather than beside it, because every
  # place on the pod that reads the bundle — the definition search order, the skill
  # tool, the session's MCP tools — is a place that has to apply it, and a set carried
  # separately is a set one of them would forget. `nil` is no restriction, which is what
  # a plane that has not been told about entitlements sends and what every grant means
  # until somebody opens the editor.
  #
  # Whether the profile lets a repository's agents and skills replace the bundle's and the
  # built-ins of the same name rides on it for the same reason (Decision 826). Only `true`
  # lets them: a plane that says nothing leaves the bundle winning, which is the side to
  # fail on. A channel with nothing published is still a pin, to nothing, so the built-ins
  # win there too and the profile's word still reaches the session.
  defp bundle_of(params) do
    case params["bundle_version"] do
      nil ->
        {:ok,
         %{
           version: nil,
           hash: nil,
           channel: params["channel"],
           dir: nil,
           upgraded_from: nil,
           repository_overrides: params["repository_overrides_bundle"] == true,
           # The profile's rule on which agents exist reaches a pod pinned to nothing
           # too: the built-ins are what it offers, and the rule is about them as well.
           agent_rule: params["agent_rule"],
           profile: params["profile"]
         }}

      version ->
        pin = %{version: version, hash: params["bundle_hash"], channel: params["channel"]}

        with {:ok, dir} <- bundle_dir(pin) do
          {:ok,
           Map.merge(pin, %{
             dir: dir,
             upgraded_from: params["bundle_upgraded_from"],
             # Why it moved (`retired`, or `raised` by its owner) and who raised it, which
             # its `config_upgraded` says and its root is told.
             upgrade_reason: params["bundle_upgrade_reason"],
             upgraded_by: params["bundle_upgraded_by"],
             upgraded_by_name: params["bundle_upgraded_by_name"],
             entitlements: params["entitlements"],
             # The worker profile's rule on which agents exist on it, which the session
             # applies to every definition it loads, subagents included; absent where the
             # profile says nothing.
             agent_rule: params["agent_rule"],
             repository_overrides: params["repository_overrides_bundle"] == true,
             # The plane's profile the session runs on, which a listing of its agents
             # names a bundle's agent's origin by (#594).
             profile: params["profile"]
           })}
        end
    end
  end

  defp bundle_dir(pin) do
    case Process.whereis(Bundles) do
      nil ->
        {:ok, nil}

      bundles ->
        case Bundles.ensure(bundles, pin) do
          {:ok, dir} ->
            {:ok, dir}

          {:error, reason} ->
            named = inspect(pin.hash || pin.version)

            {:error,
             Error.new(:unavailable, %{
               reason: "bundle #{named} is not on this pod: #{inspect(reason)}"
             })}
        end
    end
  end

  # A tree that cannot be put back because the directory the session was recorded in is
  # gone is named as such, so the plane can park the session rather than retry it; so is
  # an agent the session cannot run as here, with its name. An object store or a key
  # manager the pod cannot reach is named by `unreachable_error/1`. An exception — a
  # `Troupe.Config.Error` from a profile's config — is its message, which says what to
  # fix, where its inspected struct said nothing a person reads. Anything else is the
  # opaque failure it always was.
  #
  # Every one also carries `class` and `message` (`Manager.failure/1`): what kind of
  # failure it was and a sentence for the session's person, which the plane keeps on the
  # session's row and backs off by.
  @doc false
  @spec activation_error(term()) :: Error.t()
  def activation_error(reason) do
    {class, message} = Manager.failure(reason)
    %Error{} = refused = refusal(reason)
    %{refused | data: Map.merge(refused.data || %{}, %{class: class, message: message})}
  end

  defp refusal({:not_a_directory, path}) do
    Error.new(:not_found, %{reason: "workspace_gone", detail: to_string(path)})
  end

  defp refusal({:not_on_profile, name}) do
    Error.new(:invalid_params, %{
      reason: "agent_not_here",
      agent: name,
      detail: "#{name} is not on this profile: its agents rule takes it away"
    })
  end

  defp refusal({:unknown_agent, name}) do
    Error.new(:invalid_params, %{
      reason: "agent_not_here",
      agent: name,
      detail: "there is no agent named #{name} here"
    })
  end

  defp refusal(%{__exception__: true} = error),
    do: Error.new(:internal_error, %{reason: Exception.message(error)})

  defp refusal(reason),
    do: unreachable_error(reason) || Error.new(:internal_error, %{reason: inspect(reason)})

  # An object store the pod cannot reach is named, with its endpoint, because the
  # transport error alone said neither which host nor that it was storage; so is a key
  # manager, with its address. Both stay failures the plane may retry, and both are said
  # the same way whatever the pod was doing when it met them: activating a session,
  # forking one, reading one. `nil` for anything else, which each caller words as before.
  defp unreachable_error({:object_store_unreachable, endpoint, reason}) do
    Error.new(:unavailable, %{
      reason: "object_store_unreachable",
      endpoint: endpoint,
      detail: inspect(reason)
    })
  end

  defp unreachable_error({:kms_unreachable, address, reason}) do
    Error.new(:unavailable, %{
      reason: "kms_unreachable",
      address: address,
      detail: inspect(reason)
    })
  end

  defp unreachable_error(_reason), do: nil

  # The session's terms, as config overrides. Seconds on the wire because that is how
  # a person writes a schedule; milliseconds inside because that is what the budget
  # counts. `approvals` is `wait` unless it says `deny`: there is no `auto` a trigger
  # can ask for. `allow` is the per-tool rules a trigger's runs need to do their work
  # unasked, named one by one, which the session reads as the trigger's own layer.
  defp terms_of(%{} = terms) do
    [
      max_turns: positive(terms["max_turns"]),
      max_input_tokens: positive(terms["max_input_tokens"]),
      max_output_tokens: positive(terms["max_output_tokens"]),
      wall_clock_ms: terms["wall_clock_seconds"] |> positive() |> then(&(&1 && &1 * 1000)),
      budget_micros: positive(terms["budget_micros"]),
      approvals: if(terms["approvals"] == "deny", do: :deny),
      allow: allowed(terms["allow"])
    ]
    |> Enum.reject(&match?({_key, nil}, &1))
    |> case do
      [] -> nil
      overrides -> overrides
    end
  end

  defp terms_of(_terms), do: nil

  # The idle timeout in seconds, as the team's setting is kept, and in milliseconds inside.
  # The setting is a positive number of seconds; one longer than a timer can wait is held at
  # the longest it can, and anything that is not a positive whole number is no timeout.
  @longest_idle_seconds div(4_294_967_295, 1000)

  defp idle_ms(seconds) when is_integer(seconds) and seconds > 0,
    do: min(seconds, @longest_idle_seconds) * 1000

  defp idle_ms(_seconds), do: nil

  defp allowed([_ | _] = rules), do: Enum.filter(rules, &is_binary/1)
  defp allowed(_none), do: nil

  # The platform's switches ride in with the terms, because the terms are already the
  # channel for "configuration this session did not choose" and a second one would be a
  # second thing to keep in step. Unlike the terms, these are *always* sent: absent has
  # to mean off rather than unspecified, or a plane that stopped sending them would leave
  # every session running on whatever it last had.
  defp with_managed(overrides, %{} = managed) do
    (overrides || []) ++
      [
        managed_permission_rules_only: managed["permission_rules_only"] == true,
        managed_mcp_servers_only: managed["mcp_servers_only"] == true
      ]
  end

  defp with_managed(overrides, _none), do: overrides

  defp positive(n) when is_integer(n) and n > 0, do: n
  defp positive(_), do: nil

  # A pod with no auth server is one running without a plane at all — a test, or a
  # development daemon. Saying so is better than crashing on a push it never asked for.
  defp with_auth(fun) do
    case Process.whereis(Auth) do
      nil -> {:error, Error.new(:internal_error, %{reason: "no auth server on this pod"})}
      server -> fun.(server)
    end
  end

  defp reporter do
    case Process.whereis(Link) do
      nil -> fn _ -> :ok end
      pid -> Link.reporter(pid)
    end
  end
end
