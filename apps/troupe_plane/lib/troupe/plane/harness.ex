defmodule Troupe.Plane.Harness do
  @moduledoc """
  What a person's client may ask the plane.

  The same JSON-RPC as everything else, and deliberately a *fleet* API: it lists what
  you may use and hands you an endpoint and a token for a pod. Nothing a session
  contains passes through here, and nothing here streams. Detail streams always go
  directly to the worker, which is what keeps the plane out of the data path of a live
  session.

  Every method is answered for one `%User{}`, and the answer is what that user may see.
  A user in no enabled team with no grants sees an empty fleet and cannot create — not
  as a special case, but because every list here starts from their grants.

  Creating a session is the one interesting path, and it is a sequence of reservations
  that must each be given back if a later one fails:

      capacity (Placement) -> budget (Budget, every rung) -> row -> push to the pod -> token

  The pushes are routed rather than broadcast, because a pod is attached to exactly one
  plane replica and it is rarely the one the harness reached.
  """

  alias Troupe.KMS
  alias Troupe.ObjectStore

  alias Troupe.Plane.{
    Artifacts,
    Audit,
    Budget,
    Build,
    Bundles,
    ClientsSeen,
    ClientVersions,
    Connections,
    Drain,
    Erasure,
    Feedback,
    Fleet,
    GitHub,
    Identity,
    Invites,
    Memory,
    Names,
    News,
    Notifications,
    Placement,
    ProfileView,
    Push,
    Remote,
    Sessions,
    Signing,
    Views
  }

  alias Troupe.Plane.Artifacts.States, as: ArtifactStates
  alias Troupe.Plane.Control.Router
  alias Troupe.Plane.Fleet.{Extends, History, Scaler, Worker}
  alias Troupe.Plane.Identity.User
  alias Troupe.Plane.Memory.InEffect
  alias Troupe.Plane.Notifications.Content
  alias Troupe.Plane.Provision
  alias Troupe.Plane.Sessions.{ACL, AgentMove, Lifespan, Sensitive, Session, Share, ShareRequest}
  alias Troupe.Plane.Settings
  alias Troupe.Plane.Settings.Ladder
  alias Troupe.Plane.{Tokens, Triggers}
  alias Troupe.Plane.Triggers.Run
  alias Troupe.Protocol.{AgentDefinition, AgentRule, Digest}

  alias Troupe.Protocol.{
    Canonical,
    ClientUpdate,
    Error,
    Origin,
    Principal,
    Relay,
    SessionId,
    Token
  }

  alias Troupe.Protocol.Memory.Entries
  alias Troupe.Sessions.Fork

  require Logger

  # How long a client should wait before asking again. The scaler's interval plus the
  # time a cold worker takes to schedule, bind its volume and fetch its bundle.
  @wait_hint_ms 5_000

  # The same while the pod it was given is starting it: that ends when the pod answers.
  @starting_hint_ms 1_000

  # A session row names its owner by subject, and by name beside it where there is one.
  @owner_name [{"owner", "owner_name"}]

  # How long an archive waits for the pod: what a pod gives one session to seal, upload
  # its workspace and stop (`Troupe.Worker.Session.Manager.go_dormant/2`).
  @archive_ms 120_000

  # What a pod reports of a session whose agent thinks or runs a tool: not at rest, so a
  # raise that would move it waits, as a restart in place waits on the pod.
  @working ["thinking", "acting"]

  # How long attaching a repository waits for the pod: a clone, which the pod gives five
  # minutes, and the answer.
  @clone_ms 310_000

  # What a session reserves against its team's budget before it starts. A slice rather
  # than the whole budget, so one session cannot lock a team out; the ledger records
  # what was actually spent and the reservation is released at dormancy. A session whose
  # `terms` name a `budget_micros` reserves that instead, capped by what the team has.
  @default_slice_micros 5_000_000

  # A first prompt travels in `session.activate` and nowhere else — the plane never
  # stores it — but it still crosses the control channel once, and this is how much of
  # one it will carry.
  @max_prompt_bytes 65_536

  # Long enough for a laptop on a slow link to finish one upload, short enough that a
  # URL copied out of a log is no longer an authorisation by the time anyone reads it.
  @presign_seconds 300

  # One seal is a segment, a snapshot, a workspace tar and a manifest, plus blobs.
  @presign_keys 64

  # An origin is a label, not a payload.
  @max_origin_bytes 4_096

  @term_keys ~w(budget_micros max_turns max_input_tokens max_output_tokens wall_clock_seconds approvals allow)

  # A person's part of chat channels, which the administrator's `chat_channels` withholds.
  @chat_methods ~w(me.notifications.handle.set me.notifications.test me.notifications.channel.put
                   me.notifications.channel.delete me.notifications.channel.test)

  @typedoc """
  Who is calling, and through which door.

  `vouched_source` is what the door can say about a firing that the caller cannot say
  about itself: the in-system MCP projection knows its caller is an agent, and a caller
  at `/rpc` could only claim it. Absent means `api`, which is what a bare credential is.
  """
  @type context :: %{
          :user => User.t(),
          :platform_admin? => boolean(),
          optional(:vouched_source) => String.t()
        }

  @methods %{
    # The handshake, over a door that keeps no connection: who the token is, and what this
    # plane says to the client's version (Decision 868).
    "initialize" => :observe,
    "me" => :observe,
    "me.client_defaults" => :observe,
    "me.client_versions" => :observe,
    "me.memory" => :observe,
    # The person's own memory document, theirs alone to change.
    "me.memory.preview" => :observe,
    "me.memory.put" => :control,
    # Its history, for the person's own app: every version, two side by side, a rollback.
    "me.memory.history" => :observe,
    "me.memory.rollback" => :control,
    # An agent of theirs proposing an entry for a team's or the organisation's memory.
    "me.memory.propose" => :control,
    # What a new session of theirs in a team reads, as one list of topics.
    "memory.in_effect" => :observe,
    "me.clients" => :observe,
    # The person's browsers that take Web Push (#1315): whether the plane sends it and the
    # key a browser subscribes with, and one browser kept or forgotten.
    "me.push" => :observe,
    "me.push.subscribe" => :control,
    "me.push.unsubscribe" => :control,
    # One of those browsers named (#1347).
    "me.push.device.set" => :control,
    # What the person chose to be told about and where (#1329), and one choice kept.
    "me.notifications" => :observe,
    "me.notifications.set" => :control,
    # What became of the notifications the plane sent the person (#1345), newest first.
    "me.notifications.deliveries" => :observe,
    # The person's handle on a webhook channel, and a sample sent to it (#1346).
    "me.notifications.handle.set" => :control,
    "me.notifications.test" => :control,
    # A webhook of the person's own (#1347): made or changed, removed, and a sample.
    "me.notifications.channel.put" => :control,
    "me.notifications.channel.delete" => :control,
    "me.notifications.channel.test" => :control,
    # Platform news: what shows now that the person has not put away, and one put away.
    "me.news" => :observe,
    "me.news.dismiss" => :control,
    # Feedback the person sends, general or about a session they may read (#1542).
    "me.feedback.send" => :control,
    "me.connections.list" => :observe,
    "me.connections.grant" => :control,
    "me.connections.delete" => :control,
    "teams.list" => :observe,
    "profiles.list" => :observe,
    # What one profile gives a session of the caller's, before they start one.
    "profile.get" => :observe,
    # The names of the teams granted one profile, for an artifact's sharing menu.
    "profile.teams" => :observe,
    "sessions.list" => :observe,
    "session.get" => :observe,
    "session.open" => :observe,
    "token.mint" => :observe,
    # A session its pods could not wake tried again now, by anybody who may open it.
    "session.retry" => :control,
    "session.create" => :control,
    "session.register" => :control,
    "session.presign" => :control,
    "session.objects" => :observe,
    "session.assertion" => :control,
    "session.erasures" => :control,
    "session.erased" => :control,
    "session.pin" => :control,
    "session.unpin" => :control,
    # A session's name, as its owner calls it; the daemon's of the same name for one of
    # its own.
    "session.title.set" => :control,
    # Given to its team after it started, or taken back: its owner's alone.
    "session.visibility.set" => :control,
    # How long it lasts, throwaway, normal or persistent: its owner's alone too.
    "session.lifespan.set" => :control,
    # Marked sensitive by hand, once and for good: its owner's alone. A share of a sensitive
    # session its profile holds for a team administrator, listed and answered by them.
    "session.sensitive.set" => :control,
    "session.share_requests" => :observe,
    "session.share_request.decide" => :control,
    # A yes to what the harness proposed in it, which makes a trigger for its owner: its
    # owner's alone, as giving it to the team is.
    "session.proposal.accept" => :control,
    # Raised to its channel's current bundle version: its owner's, as archiving is.
    "session.bundle.raise" => :control,
    # Moved to another agent its profile offers, when its pod would not run it as its own:
    # its owner's, as a raise is.
    "session.agent.set" => :control,
    # A GitHub repository attached to a running or dormant session, or taken off: its
    # owner's, as a raise is.
    "session.repository.add" => :control,
    "session.repository.remove" => :control,
    "session.erase" => :control,
    "session.archive" => :control,
    "session.unarchive" => :control,
    "session.grant" => :control,
    # Inviting a person by name into a session, and taking it back (#765): a pod session's
    # grant made visible, a private session's key put in their own slot by its owner's machine.
    "session.invite" => :control,
    "session.uninvite" => :control,
    "session.invites" => :observe,
    "session.invite_slot" => :control,
    "session.keys" => :observe,
    "session.rekeyed" => :control,
    "invites.list" => :observe,
    "people.search" => :observe,
    "session.review" => :control,
    "trigger.fire" => :control,
    # The caller's own triggers, the ones under their own sponsored principal that a yes of
    # theirs made or they put: listed, put, switched off and on, removed, and run now, by
    # them as by an administrator.
    "trigger.own.list" => :observe,
    "trigger.own.runs" => :observe,
    "trigger.own.put" => :control,
    "trigger.own.disable" => :control,
    "trigger.own.enable" => :control,
    "trigger.own.delete" => :control,
    "trigger.own.run" => :control,
    "session.spawn" => :control,
    "session.fork" => :control,
    "session.share" => :control,
    "session.share.revoke" => :control,
    "session.shares" => :control,
    # Redeeming is the one method whose caller is not yet anybody in this session. They
    # are still somebody in the deployment — a link is not an account — and what the
    # capability carries was decided when it was minted, not here.
    "session.redeem" => :observe,
    # Laptop sessions offered for steering from another device (#58), and a token for one.
    "remote.list" => :observe,
    "remote.open" => :observe,
    # The laptop's daemon's own sign-in, asked with its person's token at its first offer.
    "remote.grant" => :control,
    # Artifacts (#62): what the caller may see, one with its versions, a one-time address
    # that opens it on the artifacts host, and publishing and deleting their own.
    "artifact.list" => :observe,
    "artifact.get" => :observe,
    "artifact.open" => :observe,
    # An agent on a person's own machine posting to a channel (`post_to_channel`, #1682).
    "channel.post" => :control,
    "artifact.publish" => :control,
    "artifact.delete" => :control,
    # Whose it is: given to a team, or taken back from one.
    "artifact.transfer" => :control,
    # A new version, a rollback and a pin; one text file read for the console's editor and
    # an edit previewed on the artifacts host; an upload handle for a version too large for
    # one call; links that honour sign-in, spent by the person the plane signs in through
    # one, and the owner's switch for its public links.
    "artifact.put" => :control,
    "artifact.rollback" => :control,
    "artifact.pin" => :control,
    "artifact.read" => :observe,
    # Every file of a version, in base64, for a laptop's daemon to put into a session's
    # workspace (`fs.upload` with `artifact`): reading, as `artifact.read` is.
    "artifact.files" => :observe,
    "artifact.preview" => :control,
    "artifact.upload.begin" => :control,
    "artifact.share" => :control,
    "artifact.unshare" => :control,
    # Who reads one, whole, and its owner's change of it.
    "artifact.access.get" => :observe,
    "artifact.access.set" => :control,
    "artifact.public" => :control,
    # One kept at the top of the caller's own gallery, or let go: theirs alone.
    "artifact.keep" => :control,
    # Its thread: read by whoever may open it, written by whoever holds comment or above.
    "artifact.comments" => :observe,
    "artifact.comment" => :control,
    # A comment taken back by its author, an owner or whoever may take the artifact down,
    # and its author's edit.
    "artifact.comment.delete" => :control,
    "artifact.comment.edit" => :control,
    # Its shared state document: read and saved by whoever may open it.
    "artifact.state.get" => :observe,
    "artifact.state.put" => :control,
    # As `session.redeem`: its caller is not yet anybody on this artifact, and what the link
    # gives them was decided when it was made.
    "artifact.redeem" => :observe,
    # A session's view (#1350): an address on the artifacts host that shows it, signed for a
    # person who may see the session, to frame with the bridge.
    "view.open" => :observe,
    # Where the artifacts host serves the code editor for a session's files (#1351).
    "editor.open" => :observe
  }

  @doc "Every method the plane answers, and the scope each needs."
  @spec methods() :: %{String.t() => atom()}
  def methods, do: @methods

  @doc """
  Place a session that has been waiting, and start it.

  The other half of a wait. `session.create` put the row in `pending` because the profile
  was full and growing; this is what runs when the room arrives — the same placement, the
  same push to the pod and the same first prompt, so a session that waited is
  indistinguishable afterwards from one that did not.

  Called by the scaler rather than by a client. A client that polled for its endpoint
  would be a client racing the thing that is about to give it one.

  The team and its grant are checked before anything is reserved. A session whose team
  lost the profile, or was removed, while it waited is parked read-only and gives back its
  slice, and the answer is `{:error, :no_grant}` or `{:error, :no_team}`: not a refusal
  for want of room, so the scaler goes on to the next. A session erased since the scaler
  read it is `{:error, :erased}` and stays erased, whenever the erasure landed.

  A session that waits because it was woken with no room, not created, has run before:
  its epoch was bumped by the wake, so it is past its first. It is restored, as a wake
  with room restores it, on the slice it reserved before it began to wait; a pod that does
  not take it leaves it waiting, as it leaves a create.

  The row stays `pending`, naming the pod, until the pod has answered: `active` only once
  the pod has the session, so nothing that reads the row hands out an endpoint for a
  session the pod has not made yet.
  """
  @spec admit(Session.t()) :: {:ok, map()} | {:error, term()}
  def admit(%Session{} = session) when session.epoch > 1 do
    with {:ok, _team} <- still_granted(session),
         {:ok, %{worker: worker}} <- Placement.reserve(session.profile, session.id, placing(session)),
         {:ok, _restored} <-
           restore_on_pod(worker, Sessions.get(session.id), on_failure: :requeue),
         {:ok, _session} <- admitted(session, worker, true) do
      Logger.info("troupe plane: #{session.id} waited to wake and is now on #{worker.pod_name}")
      {:ok, %{session_id: session.id, worker: worker.id}}
    else
      {:error, reason} when reason in [:no_grant, :no_team] ->
        Drain.park(session)

        Logger.info(
          "troupe plane: #{session.id} waited to wake on a profile its team may no longer use; read-only"
        )

        {:error, reason}

      # Its pod could not wake it: it waits for its next try, or is parked, and the room it
      # was given is back, so the next session in line is asked.
      {:error, {:not_woken, _row}} ->
        {:error, :not_woken}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def admit(%Session{} = session) do
    with {:ok, team} <- still_granted(session),
         {:ok, %{worker: worker}} <- Placement.reserve(session.profile, session.id),
         {:ok, _pushed} <-
           start_on_pod(worker, session, team, session.agent, session.pending_prompt,
             on_failure: :requeue
           ),
         {:ok, _session} <- admitted(session, worker, true) do
      Logger.info("troupe plane: #{session.id} waited and is now on #{worker.pod_name}")
      {:ok, %{session_id: session.id, worker: worker.id}}
    else
      {:error, reason} when reason in [:no_grant, :no_team] ->
        Drain.park(session)

        Logger.info(
          "troupe plane: #{session.id} waited on a profile its team may no longer use; read-only"
        )

        {:error, reason}

      {:error, reason} ->
        # Left pending by `on_failure: :requeue`, because this session's owner has already
        # been told it exists. The first version reused the create path's unwind, which
        # deletes the row — so a pod that was not quite ready when the scaler tried made
        # the session disappear while its owner was still politely waiting for it. The
        # cluster suite found that; no unit test could have, because in-process there is
        # no gap between a pod enrolling and a pod being able to answer.
        {:error, reason}
    end
  end

  # Erased while its pod was starting it. The erasure gave its slot back and told the pod
  # it was on, perhaps before that pod had it, so the pod is told again now that it has;
  # the row stays erased rather than being written back to `active` with no pod behind it.
  #
  # Running, it is counted into its profile's minute with how long it took from its create or
  # its wake, which is when the row's `last_active_at` was written: `waited` for one that had
  # to wait for a place, rather than only for its pod to start it.
  defp admitted(session, worker, waited) do
    case Sessions.admitted(session.id) do
      {:error, :erased} ->
        Placement.release(session.profile, session.id)
        Erasure.tell_pod(worker, session)
        {:error, :erased}

      {:ok, _running} = result ->
        History.started(session.profile, session.last_active_at, waited)
        result

      result ->
        result
    end
  end

  # `admitted/3` for a client waiting on the answer, which is told the session is gone.
  defp on_its_pod(session, worker) do
    case admitted(session, worker, false) do
      {:ok, placed} -> {:ok, placed}
      {:error, :erased} -> {:error, gone(session.id)}
      {:error, :not_found} -> {:error, Error.new(:not_found, %{session_id: session.id})}
    end
  end

  @doc "Answer one request for one user."
  @spec call(String.t(), map(), context()) :: {:ok, map()} | {:error, Error.t()}
  def call(method, params, context) do
    with {:ok, _scope} <- fetch_method(method),
         :ok <- still_a_person(context) do
      # `fork` is not a client's to send. It is how `session.fork` tells `session.create`
      # what the child came from, and a client that could set it could claim a lineage it
      # has no access to — which is a create carrying somebody else's history away.
      handle(method, Map.delete(params, "fork"), context)
    end
  end

  defp fetch_method(method) do
    case Map.fetch(@methods, method) do
      {:ok, scope} -> {:ok, scope}
      :error -> {:error, Error.new(:method_not_found, %{method: method})}
    end
  end

  # Checked on every call rather than only at sign-in, because a token outlives the
  # moment it was issued: a person deactivated at ten o'clock holds a valid plane token
  # until it expires, and every method here would otherwise go on answering them. This is
  # what makes a deprovision take effect now rather than at the next renewal.
  #
  # The row, not the token. The identity provider's decision reaches us through SCIM,
  # which writes a row; nothing re-reads a claim.
  defp still_a_person(%{user: %User{kind: "service"}}), do: :ok

  defp still_a_person(%{user: %User{subject: subject}}) do
    case Identity.get_user(subject) do
      %User{active: false} -> {:error, Error.new(:forbidden, %{reason: "account deactivated"})}
      _other -> :ok
    end
  end

  defp still_a_person(_context), do: :ok

  # -- who you are, and what you may use --------------------------------------

  # `/rpc` keeps no connection, so the handshake is a call like any other, and every later
  # call stands on its own token. What it adds to `me` is the version policy for the kind
  # of client this is: the policy as `client_update`, or `update_required`
  # for a client below the minimum or on a blocked version, with what to run. A client the
  # plane cannot place — no name it knows, as a script's — is held to no policy.
  #
  # And `policy.revision`, a digest of what the two signed answers would say now, so a
  # client that asks again every little while fetches them only when they changed (#657).
  # It is no word of the plane's on anything: a forged one makes a client ask, or not ask,
  # and what it then acts on is signed.
  defp handle("initialize", params, context) do
    info = if is_map(params["client_info"]), do: params["client_info"], else: %{}
    component = ClientUpdate.component(info["name"])

    with {:ok, me} <- handle("me", %{}, context),
         {:ok, client_update} <- client_update(component, info["version"]) do
      # Which version this person's client of this kind runs, for the administrators
      # (#657); a client refused above is not recorded.
      :ok = ClientsSeen.record(context.user, component, info)

      {:ok,
       %{
         "protocol_version" => Troupe.Protocol.version(),
         "server_info" => %{"name" => "troupe-plane", "version" => Build.version()},
         "principal" => me,
         "client_update" => client_update,
         "policy" => %{"revision" => policy_revision()},
         # What this plane takes that one before it did not, so a client offers it only
         # here: `lifespans`, `session.create`'s `lifespan` and `session.lifespan.set`. A
         # plane from before them makes every session normal, whatever it was asked.
         # `sensitive`: a row's `sensitive`, `session.sensitive.set`, `session.create`'s
         # `sensitive` and the share requests a sensitive session's profile holds.
         # `own_triggers`: `trigger.own.list`, `.put`, `.disable`, `.enable` and `.delete`,
         # and `.run`, which a plane before 0.61 answers `method_not_found`;
         # a list row's `kind` says whether a put may edit it. `web_push`: `me.push`,
         # `.subscribe` and `.unsubscribe`, whether or not the plane has push on.
         # `notifications`: `me.notifications` and `.set`. `notification_events`: the plane
         # sends its sessions' `waiting`, `turn_ended` and `loop_stopped` itself, on the watch
         # as `notifications.event`, so a client says them only of its own computer's; and
         # `me.notifications.deliveries`. `notification_webhooks`: `me.notifications`'s
         # `webhooks`, `me.notifications.handle.set` and `me.notifications.test`.
         # `notification_own_webhooks`: `me.notifications.channel.put`, `.delete` and
         # `.test`, and `me.notifications`'s `own_most`; neither of these two while the
         # administrator has chat channels off. `push_devices`: `me.push`'s `devices`,
         # `me.push.device.set`, and `me.push.unsubscribe` by `id`. `news`: `me.news` and
         # `.dismiss`. `feedback`: `me.feedback.send`, and the `feedback` notification event.
         # `channel_post`: `channel.post`, a session here posting to a marked channel.
         "capabilities" =>
           Map.merge(
             %{
               "lifespans" => true,
               "sensitive" => true,
               "own_triggers" => true,
               # `me.connections.list`'s richer rows and `me.connections.delete`.
               "connections" => true,
               "web_push" => true,
               "notifications" => true,
               "notification_events" => true,
               "push_devices" => true,
               "news" => true,
               "feedback" => true,
               "channel_post" => true
             },
             chat_capabilities()
           )
       }}
    end
  end

  defp handle("me", _params, %{user: user} = context) do
    {:ok,
     %{
       "subject" => user.subject,
       # The subjects they were known by before, so a daemon takes a private session it made
       # under one of them as theirs. Almost always empty.
       "former_subjects" => Identity.former_subjects(user),
       "display_name" => user.display_name,
       "email" => user.email,
       "kind" => user.kind,
       "teams" => Enum.map(Identity.teams_for(user), &team_json/1),
       "profiles" => granted_profiles(user),
       "platform_admin" => Map.get(context, :platform_admin?, false),
       # True for a break-glass token's caller and for nobody else, so a client can mark
       # every page it shows while the token lasts.
       "breakglass" => user.kind == "breakglass",
       "organisation" => organisation()
     }}
  end

  # What a person's own machine should talk to, for a client to offer as a starting
  # point. Anybody signed in may read it, which is exactly why there is no key in it.
  #
  # And the organisation's document (Decision 869), in a config file's shape: `defaults`,
  # what a machine reads below its person's own file, and `enforced`, what it holds every
  # layer to. Beside the fields a client from before it reads, which stay as they were.
  defp handle("me.client_defaults", _params, _context) do
    # Signed by the plane's own key (`Signing`), so a machine holds to the copy it keeps
    # only while it is the plane's word, and an edited one is refused.
    {:ok, Signing.signed("client_defaults", client_defaults_answer())}
  end

  # Each component's version policy, for `troupe update` to choose what to install by:
  # the recommended version, never a blocked one, never below the minimum (Decision 868).
  # Asked on its own rather than through `initialize`, because the client that most needs
  # it is the one `initialize` refuses.
  #
  # And where releases are to be had (`release.url`, null for GitHub's), each release under
  # it as `v<version>/`. Every component's policy stays at the top, as clients from before
  # read it; the signed body has them under `versions`, with `release` beside them.
  defp handle("me.client_versions", _params, _context) do
    %{"versions" => versions, "release" => release} = body = client_versions_body()
    signed = Signing.signed("client_versions", body)

    {:ok, versions |> Map.put("release", release) |> Map.put("signed", signed["signed"])}
  end

  # The memory documents a person's own machine reads into every session on it: the
  # organisation's and each of their teams' (`Memory.for_person/1`), none of another
  # team's, and their own last. Signed as the organisation's document is, since a machine
  # takes them as instructions and keeps a copy. Beside them, `user`: their own as they edit
  # it, with the version a save names, which is there for a document never saved or cleared.
  #
  # The poll carries what the machine's running sessions read at their last turn
  # (`sessions`, each its id, when the turn began and each document's scope, name, version
  # and hash), which the console's who-is-behind reads. Kept for the caller alone.
  #
  # `blame: true` adds `lines` to their own: who wrote each line, in which version, and from
  # which session an agent's entry came (`Memory.blame/2`), for `troupe memory --blame`.
  #
  # `entries: true` adds `entries` to each document and to their own: its `## Topic`
  # sections, each with who last changed it and when and in how many sessions it was used
  # (`InEffect.entries/2`). The poll does not ask it; a client showing memory does. Beside
  # them, the organisation's name, for "Everyone at <name>", and `roles`: whether the caller
  # is a platform admin and the teams they administer, so a client offers to change a level
  # only to whoever the plane lets change it, and says who can otherwise. The plane still
  # decides at every save.
  defp handle("me.memory", params, %{user: user} = context) do
    :ok = Memory.machine(user, params["sessions"])
    own = Memory.own(user)

    own =
      if params["blame"] == true and is_binary(user.id),
        do: Map.put(own, "lines", Memory.blame(user)),
        else: own

    documents = Memory.for_person(user)

    # The person's own proposals for a team's or the organisation's memory, pending or
    # decided this week: the app shows a pending one under its level, and a daemon tells
    # the session one came from what became of it.
    answer = %{
      "documents" => documents,
      "user" => own,
      "organisation" => organisation(),
      "proposals" => Memory.Proposals.own(user)
    }

    # With entries, every team of the caller's by name too, a team with no document among
    # them, so a client lists each as a level of its own.
    answer =
      if params["entries"] == true,
        do:
          %{
            answer
            | "documents" => Enum.map(documents, &with_entries(&1, user)),
              "user" =>
                Map.put(own, "entries", with_entries(%{"scope" => "user"}, user)["entries"])
          }
          |> Map.put("teams", user |> Identity.teams_for() |> Enum.map(& &1.name) |> Enum.sort())
          |> Map.put("roles", memory_roles(user, context)),
        else: answer

    {:ok, "memory" |> Signing.signed(answer) |> with_artifact_comments(user, params)}
  end

  # What is in effect for a new session of the caller's in one of their teams (the one
  # named, their first by name where none is), and on a worker profile they may use through
  # it where one is named: one list of topics, the closest level's entry on each with what it
  # replaces (`InEffect.in_effect/3`). Any person signed in, for themselves.
  defp handle("memory.in_effect", params, %{user: user}) do
    with :ok <- own_memory(user),
         {:ok, team} <- effect_team(user, params["team"]),
         {:ok, profile} <- effect_profile(user, team, params["profile"]) do
      {:ok, user |> InEffect.in_effect(team, profile) |> Map.put("organisation", organisation())}
    end
  end

  # What saving a text as the person's own memory would do, written nowhere: the lines it
  # changes, its size against the limit. Refused as the save would be.
  defp handle("me.memory.preview", params, %{user: user}) do
    with :ok <- own_memory(user),
         {:ok, text} <- memory_text(params) do
      own = Memory.own(user)

      {:ok,
       %{
         "version" => own["version"],
         "bytes" => byte_size(text),
         "limit" => own["limit"],
         "unchanged" => own["text"] == text,
         "diff" => Memory.diff(own["text"], text),
         "effect" =>
           "Every session you run reads it from its next turn: on the plane's pods at once, and " <>
             "on your machines within five minutes, after your organisation's memory and before " <>
             "the repository's files. The plane's platform administrators may read it, and " <>
             "the audit records each read."
       }}
    end
  end

  # The person's own memory, saved: `text` over `version` (the version edited, 0 for none),
  # the whole document as they wrote it; or `append`, one entry under a heading of the day,
  # which is what a daemon sends for `remember` to the person's memory. Never anybody
  # else's: the caller's own, by their token.
  defp handle("me.memory.put", params, %{user: user}) do
    with :ok <- own_memory(user),
         {:ok, saved} <- save_own(user, params) do
      {:ok, own_saved(user, saved)}
    end
  end

  # An agent of the person's, on their machine, proposing one entry for a team's memory or
  # the organisation's (`remember` to `team` or `organisation`), through their daemon: kept
  # for an administrator to accept or decline, written into no document. A team is one of
  # theirs: the one named, or their only one; with several and none named, the refusal names
  # them. `session` and `agent` say where it came from, which the person's own answer
  # carries back so the daemon tells that session what became of it.
  defp handle("me.memory.propose", params, %{user: user}) do
    with :ok <- own_memory(user),
         {:ok, scope, team} <- proposal_level(user, params["scope"], params["team"]) do
      opts = [topic: params["topic"], where: "machine"] ++ written_from(params)

      case Memory.Proposals.propose(user, scope, team, params["append"], opts) do
        {:ok, proposal} -> {:ok, Memory.Proposals.json(proposal)}
        {:error, :off} -> {:error, Error.new(:forbidden, %{reason: Memory.Proposals.off_reason()})}
        {:error, :throwaway} -> {:error, Error.new(:forbidden, %{reason: Memory.Proposals.throwaway_reason()})}
        {:error, :sensitive} -> {:error, Error.new(:forbidden, %{reason: Memory.Proposals.sensitive_reason()})}
        {:error, :no_person} -> own_memory(nil)
        {:error, reason} -> invalid(reason)
      end
    end
  end

  # The person's own memory's history, theirs alone as the document is: every version with
  # who saved it and when, newest first; `version`'s text (the one in force where none is
  # named) beside `against`'s (the version before it where none is named), and the plane's
  # line diff between them, as the console's editor has them for the organisation's levels.
  defp handle("me.memory.history", params, %{user: user}) do
    with :ok <- own_memory(user),
         {:ok, shown} <- own_version(user, params["version"]),
         {:ok, before} <- own_against(user, shown, params["against"]) do
      {:ok,
       %{
         "versions" => user |> Memory.versions() |> Enum.map(&Memory.summary/1),
         "version" => shown && shown.version,
         "text" => (shown && shown.text) || "",
         "against" => before && before.version,
         "against_text" => before && before.text,
         "diff" => Memory.diff(before && before.text, shown && shown.text)
       }}
    end
  end

  # A rollback of the person's own: version `to`'s text saved as the next version, over
  # `version` as every save is, audited as `memory.put` with `rolled_back_to` and a note, so
  # its lines keep who wrote them in the version brought back. Answered as `me.memory.put` is.
  defp handle("me.memory.rollback", params, %{user: user}) do
    with :ok <- own_memory(user),
         {:ok, to} <- rollback_to(params["to"]),
         {:ok, %{text: text}} <- own_version(user, to),
         {:ok, saved} <- own_rollback(user, text, to, params["version"]) do
      {:ok, own_saved(user, saved)}
    end
  end

  # Artifacts (`Artifacts`): every answer is what the caller may see, read now, and one
  # they may not is not there. A client publishes for its person, naming the session it
  # came from as provenance; a pod's agent publishes over its control link instead, where
  # the plane reads the session off its own row.
  # A post from a session on the person's own machine, which the plane holds no row of
  # unless it is kept here as private: its sensitive mark counts with the daemon's word.
  defp handle("channel.post", params, %{user: user}) do
    case params["session_id"] do
      session_id when is_binary(session_id) and session_id != "" ->
        row = Sessions.get(session_id)
        own = if row && row.owner_subject == user.subject, do: row
        caller = %{owner: user, session: own, session_id: session_id, via: "laptop"}

        Content.post(caller, params)

      _none ->
        {:error, Error.new(:invalid_params, %{field: "session_id", reason: "is needed"})}
    end
  end

  defp handle("artifact.list", params, %{user: user} = context) do
    with :ok <- listed_session(params["session_id"]) do
      Artifacts.list(
        user,
        Map.take(params, ["mine", "shared", "teams", "team", "visibility", "session_id"]),
        platform_admin?: admin?(context)
      )
    end
  end

  defp handle("artifact.put", params, %{user: user} = context),
    do: Artifacts.put(user, params, platform_admin?: admin?(context))

  defp handle("artifact.rollback", %{"id" => id} = params, %{user: user} = context),
    do: Artifacts.rollback(id, params["version"], user, platform_admin?: admin?(context))

  defp handle("artifact.pin", %{"id" => id} = params, %{user: user} = context),
    do: Artifacts.pin(id, params["version"], user, platform_admin?: admin?(context))

  defp handle("artifact.read", %{"id" => id} = params, %{user: user} = context),
    do: Artifacts.read(id, user, params, platform_admin?: admin?(context))

  defp handle("artifact.files", %{"id" => id} = params, %{user: user} = context),
    do: Artifacts.files(id, user, params, platform_admin?: admin?(context))

  defp handle("artifact.preview", %{"id" => id} = params, %{user: user} = context),
    do: Artifacts.preview(id, user, params, platform_admin?: admin?(context))

  defp handle("artifact.upload.begin", params, %{user: user}),
    do: Artifacts.begin_upload(user, params)

  defp handle("artifact.share", %{"id" => id} = params, %{user: user} = context),
    do: Artifacts.share(id, user, params, platform_admin?: admin?(context))

  defp handle("artifact.unshare", %{"id" => id} = params, %{user: user} = context),
    do: Artifacts.unshare(id, user, params, platform_admin?: admin?(context))

  # Who reads it, whole, for its owner; and its owner's change of that, each part named
  # applied as the difference from what is there.
  defp handle("artifact.access.get", %{"id" => id}, %{user: user} = context) when is_binary(id),
    do: Artifacts.access(id, user, platform_admin?: admin?(context))

  defp handle("artifact.access.set", %{"id" => id} = params, %{user: user} = context) when is_binary(id),
    do:
      Artifacts.set_access(id, user, Map.take(params, ["teams", "people", "organisation"]),
        platform_admin?: admin?(context)
      )

  defp handle("artifact.public", %{"id" => id, "enabled" => enabled}, %{user: user} = context)
       when is_boolean(enabled),
       do: Artifacts.public_links(id, enabled, user, platform_admin?: admin?(context))

  defp handle("artifact.comments", %{"id" => id}, %{user: user} = context),
    do: Artifacts.comments(id, user, platform_admin?: admin?(context))

  defp handle("artifact.comment", %{"id" => id} = params, %{user: user} = context),
    do: Artifacts.comment(id, user, params["body"], platform_admin?: admin?(context))

  defp handle("artifact.comment.delete", %{"id" => id} = params, %{user: user} = context),
    do: Artifacts.delete_comment(id, user, params["comment"], platform_admin?: admin?(context))

  defp handle("artifact.comment.edit", %{"id" => id} = params, %{user: user} = context),
    do: Artifacts.edit_comment(id, user, params["comment"], params["body"], platform_admin?: admin?(context))

  defp handle("artifact.state.get", %{"artifact" => id}, %{user: user} = context) when is_binary(id),
    do: Artifacts.state(id, user, platform_admin?: admin?(context))

  defp handle("artifact.state.put", %{"artifact" => id} = params, %{user: user} = context) when is_binary(id),
    do: Artifacts.put_state(id, user, params["document"], params["version"], platform_admin?: admin?(context))

  defp handle(method, _params, _context) when method in ~w(artifact.state.get artifact.state.put),
    do: {:error, Error.new(:invalid_params, %{field: "artifact", reason: "#{method} takes an artifact's id as artifact"})}

  defp handle("artifact.redeem", %{"token" => token}, %{user: user}) when is_binary(token),
    do: Artifacts.redeem_link(token, user)

  defp handle("artifact.redeem", _params, _context),
    do: {:error, Error.new(:invalid_params, %{reason: "artifact.redeem takes a link's token"})}

  defp handle("artifact.keep", %{"id" => id} = params, %{user: user} = context) when is_binary(id),
    do: Artifacts.keep(id, params["on"], user, platform_admin?: admin?(context))

  defp handle("artifact.keep", _params, _context),
    do:
      {:error,
       Error.new(:invalid_params, %{
         reason: "artifact.keep takes an artifact's id and on, true or false"
       })}

  defp handle("artifact.public", _params, _context),
    do:
      {:error,
       Error.new(:invalid_params, %{
         reason: "artifact.public takes an artifact's id and enabled, true or false"
       })}

  defp handle("artifact.get", %{"id" => id}, %{user: user} = context),
    do: Artifacts.get(id, user, platform_admin?: admin?(context))

  defp handle("artifact.open", %{"id" => id} = params, %{user: user} = context),
    do: Artifacts.ticket(id, user, platform_admin?: admin?(context), version: params["version"])

  defp handle("view.open", %{"id" => id}, %{user: user}) when is_binary(id), do: Views.open(id, user)

  defp handle("view.open", _params, _context),
    do: {:error, Error.new(:invalid_params, %{field: "id", reason: "view.open takes a view's id"})}

  defp handle("editor.open", _params, _context), do: Views.editor()

  defp handle("artifact.publish", params, %{user: user} = context) do
    Artifacts.publish(user, params,
      platform_admin?: admin?(context),
      origin: Map.take(params, ["session_id", "agent"])
    )
  end

  defp handle("artifact.delete", %{"id" => id}, %{user: user} = context),
    do: Artifacts.delete(id, user, platform_admin?: admin?(context))

  defp handle("artifact.transfer", %{"id" => id} = params, %{user: user} = context),
    do: Artifacts.transfer(id, params["to"], user, platform_admin?: admin?(context))

  defp handle(method, _params, _context)
       when method in ~w(artifact.get artifact.open artifact.delete artifact.rollback artifact.pin
                         artifact.read artifact.preview artifact.share artifact.unshare
                         artifact.transfer artifact.comments artifact.comment
                         artifact.comment.delete artifact.comment.edit artifact.access.get
                         artifact.access.set),
       do: {:error, Error.new(:invalid_params, %{reason: "#{method} takes an artifact's id"})}

  # Which version each of the caller's own clients last ran, and how that stands against
  # the plane's policy now: the line a person's own console shows, as an administrator's
  # Client versions page says it of them. Nobody else's.
  defp handle("me.clients", _params, %{user: user}) do
    {:ok, %{"clients" => ClientsSeen.of(user)}}
  end

  defp handle("me.push", _params, %{user: user}), do: Push.about_for(user)

  defp handle("me.push.subscribe", params, %{user: user}), do: Push.subscribe(user, params)

  defp handle("me.push.unsubscribe", params, %{user: user}), do: Push.unsubscribe(user, params)

  defp handle("me.push.device.set", params, %{user: user}), do: Push.name_device(user, params)

  defp handle("me.notifications", _params, %{user: user}), do: {:ok, Notifications.of(user)}

  defp handle("me.notifications.set", params, %{user: user}), do: Notifications.set(user, params)

  defp handle("me.notifications.deliveries", params, %{user: user}),
    do: Notifications.Deliveries.of(user, params)

  # A person's part of chat channels answers as a plane without them does while the
  # administrator has them off: `method_not_found`, which a client reads as not offered.
  defp handle(method, params, context) when method in @chat_methods do
    if Notifications.chat_channels?(),
      do: chat(method, params, context),
      else:
        {:error,
         Error.new(:method_not_found, %{
           method: method,
           reason: "chat channels are switched off on this plane"
         })}
  end

  defp handle("me.news", _params, %{user: user}), do: {:ok, News.of(user)}

  defp handle("me.news.dismiss", params, %{user: user}), do: News.dismiss(user, params["id"])

  defp handle("me.feedback.send", params, %{user: user}), do: Feedback.submit(user, params)

  defp handle("teams.list", _params, %{user: user}) do
    {:ok, %{"teams" => Enum.map(Identity.teams_for(user), &team_json/1)}}
  end

  # Only granted profiles, and for each one what a person actually needs in order to
  # choose: whether there is anywhere to put a session right now, and what a session
  # created there will have — which agents it may start as, which skills and MCP servers
  # the channel's current bundle gives it. `max_sessions` beside the room is what tells
  # "full, a create waits for the next place" from "at the ceiling, a create is refused",
  # and `teams` is who a session there would be open to.
  defp handle("profiles.list", _params, %{user: user}) do
    profiles =
      user
      |> granted_profiles()
      |> Enum.map(fn profile ->
        row = Fleet.get_profile(profile)
        room = Fleet.room(profile, row)

        %{
          "name" => profile,
          "pods" => Enum.map(room.workers, &worker_json(&1, MapSet.member?(room.gone, &1.id))),
          "capacity" => room.capacity,
          "active_sessions" => room.active_sessions,
          "healthy_pods" => Enum.count(room.placeable, & &1.healthy),
          "max_sessions" => ceiling_of(row),
          # How many GitHub repositories a session here may hold, or null where the profile
          # has no spec.github and a new session is offered none.
          "max_repositories" => GitHub.Policy.max_repositories(profile),
          "teams" => ProfileView.team_names(user, profile)
        }
        |> Map.merge(offering_json(profile, entitlements_of(user, profile)))
      end)

    {:ok, %{"profiles" => profiles}}
  end

  # One profile as a session of the caller's would have it, composed by
  # `Troupe.Plane.ProfileView`; `team` narrows it to one of theirs, as `session.create`'s does.
  defp handle("profile.get", params, %{user: user} = context) do
    case {required_string(params, "name"), params["team"]} do
      {{:ok, name}, team} when is_nil(team) or is_binary(team) ->
        ProfileView.get(user, name, team: team, platform_admin?: admin?(context))

      {{:ok, _name}, _team} ->
        invalid("team is a name")

      {error, _team} ->
        error
    end
  end

  # Which of the servers on the caller's profiles act as *them*, and whether they have
  # connected each one.
  #
  # Whether, never what. The plane can see that a slot exists — `list` on the key
  # manager's metadata, which answers versions and timestamps — and cannot read a value
  # under `people/` at all. That is the whole of what a panel needs to say "Ada has
  # connected Jira" and the most it should ever be able to say.
  defp handle("me.connections.list", _params, %{user: user}) do
    triggers = Triggers.Own.naming_connections(user)

    connections =
      for {profile, server} <- person_servers_for(user) do
        {connected, updated_at} =
          case Connections.state(User.kms_name(user), server.slot) do
            {:ok, {:present, at}} -> {true, at}
            _absent_or_unasked -> {false, nil}
          end

        %{
          "profile" => profile,
          "server" => server.name,
          "slot" => server.slot,
          "connected" => connected,
          # A value the person put in the key manager, the one kind there is.
          "kind" => "value",
          "updated_at" => updated_at,
          "summary" => server.summary,
          "host" => server.host,
          "triggers" =>
            for(
              t <- triggers,
              t.profile == profile and server.name in t.connections,
              do: %{"team" => t.team, "name" => t.name}
            )
        }
      end

    {:ok, %{"connections" => connections}}
  end

  # Taken back by its person: every version of it. Any slot written as one, so a server
  # gone from the bundle can still be cleared, and nothing there is done already.
  defp handle("me.connections.delete", params, %{user: user}) do
    with {:ok, slot} <- required_string(params, "slot"),
         :ok <- if(Connections.slot_name?(slot), do: :ok, else: invalid("slot is a slot's name")),
         :ok <- Connections.delete(User.kms_name(user), slot) do
      servers =
        for({_profile, server} <- person_servers_for(user), server.slot == slot, do: server.name)
        |> Enum.uniq()

      {:ok, _audit} =
        Audit.record(user.subject, "connection.delete", slot, %{"servers" => servers})

      {:ok, %{"slot" => slot, "connected" => false}}
    end
  end

  # What a client needs in order to write its own credential, and nothing it could use to
  # read anybody's.
  #
  # **No value crosses the plane.** `grant` does not take one and does not return one: it
  # returns an assertion the plane has just signed for the caller's own name at the key
  # manager, and the client exchanges that with the key manager itself for a token scoped
  # to its own subtree. The plane is never in possession of a credential that could read the slot —
  # which is stronger than handing back a token it minted, because a token it minted is a
  # token it held.
  #
  # The same grant is how a person *removes* one. Deletion is theirs, always: an admin can
  # retire a server from the bundle and can neither read nor remove somebody's credential.
  defp handle("me.connections.grant", params, %{user: user}) do
    slots = user |> person_servers_for() |> Enum.map(fn {_p, s} -> s.slot end)

    with {:ok, slot} <- required_string(params, "slot"),
         :ok <- Connections.known_slot(slots, slot) do
      case Connections.grant(User.kms_name(user), slot) do
        {:ok, grant} -> {:ok, grant}
        {:error, %Error{} = error} -> {:error, error}
      end
    end
  end

  # -- listing sessions -------------------------------------------------------

  defp handle("sessions.list", params, %{user: user}) do
    options =
      []
      |> put_option(:profile, params["profile"])
      |> put_option(:kind, params["kind"])
      |> put_option(:lifespan, params["lifespan"])
      |> put_option(:state, params["state"])
      |> put_option(:status, params["status"])
      |> put_option(:origin, params["origin"])
      |> put_option(:trigger, params["trigger"])
      |> put_option(:source, params["source"])
      |> put_option(:needs_review, params["needs_review"])
      |> put_option(:limit, params["limit"])
      # The list is the sessions not archived; `archived: true` is the archived ones.
      |> put_option(:archived, params["archived"] == true)

    sessions = Sessions.visible_to(user, options)
    {:ok, %{"sessions" => session_rows(sessions, user)}}
  end

  # Laptop sessions offered for steering from another device (#58): the caller's own, from
  # any of their laptops, and those shared with them. Each says whether its laptop is there
  # (`online`, or `offline` since when), and to its owner whom it is shared with.
  defp handle("remote.list", _params, %{user: user}) do
    {:ok, %{"sessions" => Remote.rows(user)}}
  end

  # A laptop's daemon at its first offer, with the token its person's client handed it: a
  # grant of its own for that person and device, which it keeps in its operating system's
  # credential store and exchanges at `/auth/relay` for the laptop's door alone, so an offer
  # outlasts the client that made it. Refused where a team of the person's forbids offering.
  defp handle("remote.grant", params, %{user: user}) do
    Remote.grant(user, params["device"])
  end

  # What a client attaches with: the relay's address and a token for this session alone,
  # at the caller's role, with the relay's audience, so it opens neither a pod nor `/rpc`.
  # Asked again for a fresh token on the same view. A laptop that is not there is
  # `unavailable` with `offline_since`, and nothing waits for it.
  defp handle("remote.open", params, %{user: user}) do
    with {:ok, offer, role} <- Remote.access(params["session_id"], user),
         {:ok, _laptop} <- remote_online(offer) do
      claims = %{
        "sub" => user.subject,
        "name" => user.display_name,
        "session_id" => offer.session_id,
        "role" => role,
        "scopes" => Enum.map(Relay.scopes(role), &Atom.to_string/1)
      }

      case Tokens.mint(claims, audience: Remote.audience()) do
        {:ok, token, payload} ->
          {:ok,
           %{
             "session_id" => offer.session_id,
             "kind" => "remote",
             "state" => "active",
             "endpoint" => relay_endpoint(),
             "role" => if(role == "control", do: "collaborator", else: "viewer"),
             "your_role" => if(offer.owner_subject == user.subject, do: "owner", else: role),
             "token" => token,
             "expires_at" => payload["exp"]
           }}

        {:error, reason} ->
          {:error,
           Error.new(:unavailable, %{reason: "no token could be minted: #{inspect(reason)}"})}
      end
    end
  end

  defp handle("session.get", params, %{user: user}) do
    with {:ok, session} <- visible(params["session_id"], user, :erasing) do
      {:ok, session_json(session, user)}
    end
  end

  # -- creating ---------------------------------------------------------------

  defp handle("session.create", params, %{user: user} = context) do
    # Where a run starts is the plane's to say (`context`), never a client's: `fork` is
    # stripped from every client's params.
    params = rerun_params(params, context[:rerun_from])
    profile = params["profile"]

    # The row comes first because reserving capacity *places* the session, and a
    # placement is a conditional write against the row rather than a note in a process.
    # Everything after it unwinds on failure, the row included.
    # Everything a client can get wrong is checked before the row exists: a bad prompt
    # or term refused here has cost nothing, where one refused after placing would have
    # spent a slot and a reservation on a typo.
    with {:ok, team} <- team_for(user, profile, params["team"]),
         {:ok, agent} <- agent_for(profile, team, params["agent"]),
         {:ok, prompt} <- prompt_for(params["prompt"]),
         # Before the terms, because whose cap a slice is trimmed against depends on who
         # the run is answerable to, and that is what the origin says.
         {:ok, origin} <- origin_for(params["origin"]),
         answerable = answerable_for(%{origin: origin, owner_subject: user.subject}),
         {:ok, terms} <- terms_for(params["terms"], team, answerable, profile),
         {:ok, held} <- repositories_for(params, profile, team),
         {:ok, lifespan} <- lifespan_param(params["lifespan"], :create),
         {:ok, sensitive?} <- sensitive_param(params["sensitive"]),
         {:ok, session_id} <- session_id_for(params["session_id"]),
         params = Map.put(params, "repositories", held),
         params = Map.put(params, "lifespan", lifespan),
         params = Map.put(params, "agent", agent),
         {:ok, session} <-
           create_row(session_id, user, team, profile, params, terms, origin, context[:private_to]),
         # Sensitive from its first call where its creator says so, or where it is spawned
         # or forked from a sensitive session, which its first activation carries.
         {:ok, session} <- marked(session, sensitive?, context[:sensitive_from], user),
         {:ok, _budget} <- reserve_budget(team, session),
         {:ok, placement} <- place_or_wait(session, prompt) do
      started(placement, session, team, user, agent, prompt)
    end
  end

  @doc false
  # A sibling, started by an agent that is already inside the system.
  #
  # `session.create` with the parent's profile and team, and with the parent's offering
  # as the ceiling: the caller may name an agent the *parent* could have run and not
  # merely one the team may. That is the guardrail 2e rests on, and it is a real
  # narrowing rather than a restatement — a team's grant is usually wider than any one
  # session's, and a sibling that could reach the whole grant would be a way for a
  # session to acquire an agent its own offering excluded.
  #
  # Not called `session.create`, because it is not that method with an extra argument: it
  # takes its profile, its team and its ceiling from another session, and a caller who
  # thought otherwise would be surprised by every one of those.
  defp handle("session.spawn", params, %{user: user} = context) do
    with {:ok, parent} <- visible(params["parent"], user),
         :ok <- spawnable(parent),
         {:ok, agent} <- agent_within(parent, params["agent"]),
         {:ok, prompt} <- prompt_for(params["prompt"]) do
      session_id = generate_id()

      handle(
        "session.create",
        %{
          "session_id" => session_id,
          "profile" => parent.profile,
          "team" => team_name(parent),
          "agent" => agent,
          "prompt" => prompt,
          "title" => params["title"],
          "terms" => params["terms"],
          # A sibling is as visible as its parent and no more. A private session that
          # could spawn a team-visible one would be a way to publish its own work.
          "visibility" => parent.visibility,
          # And it works on its parent's repositories, checked again as a create checks them.
          "repository" => lineage(parent, :one),
          "repositories" => lineage(parent, :several),
          "origin" =>
            Origin.agent(
              parent: parent.id,
              session_id: session_id,
              payload_digest: Canonical.hash(%{"prompt" => prompt}),
              principal: Principal.of(parent.owner_subject, user.subject)
            )
        }
        |> Map.reject(fn {_key, value} -> is_nil(value) end),
        inherited(context, parent)
      )
    end
  end

  @doc false
  # A second cursor into a log: the same session, from a point, going somewhere else.
  #
  # `session.create` with a lineage, and deliberately so. A fork is a new session for
  # budget, retention, key and erasure — so it goes down the same path as any other create
  # and pays for itself, rather than being a cheap second view of something already paid
  # for. What makes it a fork is three columns and one instruction to the pod.
  #
  # The pod does the copying, because the pod is the only place both keys are ever in
  # memory. The plane names the parent and the point; it never sees an event.
  defp handle("session.fork", params, %{user: user} = context) do
    with {:ok, parent} <- visible(params["session_id"], user),
         :ok <- forkable(parent, user),
         {:ok, reason} <- fork_reason(params["reason"]),
         {:ok, seq} <- fork_seq(params["seq"], parent),
         :ok <- fork_shape(parent, reason),
         :ok <- unshared_import(parent, reason),
         {:ok, profile} <- fork_profile(parent, params["profile"]) do
      session_id = generate_id()

      handle(
        "session.create",
        %{
          "session_id" => session_id,
          "profile" => profile,
          "team" => params["team"] || team_name(parent),
          "title" => params["title"],
          # As visible as its parent and no more, except an import, which is a private
          # session becoming a team one and says so by being asked for.
          "visibility" => if(reason == "import", do: "team", else: parent.visibility),
          # Normal unless asked: a fork is the way to keep what a throwaway session found,
          # and a persistent parent's fork is a new session that has not asked to stay.
          "lifespan" => params["lifespan"],
          # The parent's repositories, checked again against the profile the fork starts on.
          "repository" => lineage(parent, :one),
          "repositories" => lineage(parent, :several),
          "fork" => %{
            "parent" => parent.id,
            "parent_team" => team_name(parent),
            "seq" => seq,
            "reason" => reason,
            "actor" => %{"kind" => "user", "subject" => user.subject}
          }
        }
        |> Map.reject(fn {_key, value} -> is_nil(value) end),
        inherited(context, parent)
      )
    end
  end

  # -- sharing by capability --------------------------------------------------

  @doc false
  # A link that carries a role rather than a name.
  #
  # The ACL is the right answer when the person has an account and you know which one.
  # This is the other half of what people mean by sharing: *send them this*, with an end
  # date on it, revocable on its own without touching anything else they have.
  #
  # Everything about what the capability may carry is settled here. The role may not
  # exceed what the person minting it holds, it is never `admin`, and it is bounded by the
  # team's ACL — a team whose members may not steer cannot have a link minted that lets
  # somebody steer. None of it is asked again at redemption, because a link that re-derived
  # its authority from the sharer would stop working when they changed teams, and what a
  # recipient can see would depend on something they cannot see.
  defp handle("session.share", params, %{user: user}) do
    with {:ok, session} <- visible(params["session_id"], user),
         :ok <- owner_only(session, nil),
         {:ok, mine} <- sharer_scope(user, session),
         {:ok, role} <- share_role(params["role"], mine),
         :ok <- share_within_team(session, role),
         :ok <- Sensitive.check(session, "link", %{"role" => role}, user),
         {:ok, expires_at} <- share_expiry(params["expires_in_seconds"]) do
      attrs = %{
        role: role,
        created_by: user.subject,
        expires_at: expires_at,
        audience: presence(params["audience"])
      }

      case Sessions.mint_share(session.id, attrs) do
        {:ok, share, secret} ->
          announce_share(session, share, "share_created")

          {:ok, _audit} =
            Audit.record(user.subject, "session.share", session.id, %{
              "share" => share.id,
              "role" => share.role,
              "expires_at" => DateTime.to_iso8601(share.expires_at)
            })

          # The secret is in the answer and in nothing else: not in the audit row, not in
          # the event, and not in the row it came from. Whoever minted it has it now or
          # mints another.
          {:ok, Map.put(share_json(share), "secret", secret)}

        {:error, changeset} ->
          {:error, invalid_row(changeset)}
      end
    end
  end

  @doc false
  # End one capability and nothing else. Removing somebody from the ACL ends every route
  # they had; this ends this link, and not their membership, their team's view of the
  # session, or another link they were sent.
  defp handle("session.share.revoke", params, %{user: user}) do
    with {:ok, share} <- share_of(params["share"], params["session_id"]),
         {:ok, session} <- visible(share.session_id, user),
         {:ok, _mine} <- sharer_scope(user, session),
         {:ok, revoked} <- Sessions.revoke_share(share, user.subject, presence(params["reason"])) do
      announce_share(session, revoked, "share_revoked")

      {:ok, _audit} =
        Audit.record(user.subject, "session.share.revoke", session.id, %{"share" => share.id})

      {:ok, share_json(revoked)}
    end
  end

  @doc false
  # Every link over this session, live, expired and revoked alike. Somebody deciding
  # whether to revoke one needs to see the ones that already stopped working, or they
  # revoke the wrong one.
  defp handle("session.shares", params, %{user: user}) do
    with {:ok, session} <- visible(params["session_id"], user),
         {:ok, _mine} <- sharer_scope(user, session) do
      {:ok,
       %{
         "session_id" => session.id,
         "shares" => session.id |> Sessions.shares_of() |> Enum.map(&share_json/1)
       }}
    end
  end

  @doc false
  # Presenting a link. Three questions, all of them about the share: does it exist, is it
  # still live, and — where it named somebody — is this them. What the sharer may do today
  # is not one of them.
  defp handle("session.redeem", params, %{user: user}) do
    with {:ok, secret} <- required_string(params, "secret"),
         {:ok, share} <- redeemed(secret, user),
         session when not is_nil(session) <- Sessions.get(share.session_id),
         {:ok, _audit} <-
           Audit.record(user.subject, "session.redeem", session.id, %{"share" => share.id}) do
      minted(session, user, Share.role_name(share))
    else
      nil -> {:error, Error.new(:not_found, %{reason: "that session is gone"})}
      {:error, %Error{} = error} -> {:error, error}
      {:error, reason} -> {:error, Error.new(:internal_error, %{reason: inspect(reason)})}
    end
  end

  # -- private sessions -------------------------------------------------------

  # A session that runs on somebody's laptop and is sealed with a key only they hold.
  # The plane keeps the row so a second device can find it, and keeps nothing else: no
  # profile, no team, no pod, and a key path no operator role covers.
  #
  # `claim` is the fence. Two devices waking on the same session both send the epoch
  # they last saw; one moves it and the other is told its copy is stale, on the seal it
  # was about to make rather than by a message it would not be awake to receive.
  defp handle("session.register", params, %{user: user}) do
    with {:ok, session_id} <- required_string(params, "session_id"),
         :ok <- registrable(session_id, user) do
      params = Map.put(params, "session_id", session_id)

      case register_or_claim(params, user) do
        {:ok, session} -> {:ok, session_json(session, user)}
        {:error, :stale_epoch} -> {:error, stale(session_id)}
        {:error, :erased} -> {:error, gone(session_id)}
        {:error, :not_yours} -> {:error, Error.new(:forbidden, %{session_id: session_id})}
        {:error, :not_found} -> {:error, Error.new(:not_found, %{session_id: session_id})}
        {:error, %Ecto.Changeset{} = changeset} -> {:error, invalid_row(changeset)}
      end
    end
  end

  # Presigned URLs, because the plane must not be on the path of the bytes and a laptop
  # must not hold an object-storage credential. The signature covers one method and one
  # key for five minutes; the key must be under this session's prefix, which is checked
  # here rather than trusted, because a signer that signs whatever it is handed is an
  # object-storage credential with extra steps.
  #
  # A daemon sealing names the `epoch` it holds, and one another device has claimed past
  # is refused `stale_version` before anything is signed: the device that lost the session
  # learns it before it writes under the prefix, not at the report after (Decision 800).
  # Naming none signs as before, for a restore, which holds no epoch, and a daemon from
  # before this.
  defp handle("session.presign", params, %{user: user}) do
    with {:ok, session_id} <- required_string(params, "session_id"),
         {:ok, session} <- own_or_invited(session_id, user, params["method"]),
         :ok <- held(session, params["epoch"]),
         {:ok, method} <- presign_method(params["method"]),
         {:ok, keys} <- presign_keys(params, session) do
      store = ObjectStore.from_env()

      urls =
        Map.new(keys, fn key ->
          {key, ObjectStore.presign(store, method, key, ttl: @presign_seconds)}
        end)

      Audit.record(user.subject, "session.presign", session.id, %{
        "method" => params["method"],
        "keys" => map_size(urls)
      })

      {:ok, %{"session_id" => session.id, "expires_in" => @presign_seconds, "urls" => urls}}
    end
  end

  # What a daemon needs in order to make this session's key: an assertion for its own
  # owner, and where to spend it. The same shape `me.connections.grant` answers, and for
  # the same reason — the plane signs a statement of who the caller is and holds no token
  # that could read what the caller then writes. The key is under the owner's name at the
  # key manager, which the answer carries, so a device signed in under a subject they have
  # been moved to finds the key another made before the move (Decision 755).
  #
  # The session has to be registered first. That is not ceremony: it is what makes this a
  # statement about a session the plane knows is theirs, and it is where a deactivated
  # person is stopped, since every method here goes through that check.
  defp handle("session.assertion", params, %{user: user}) do
    with {:ok, session_id} <- required_string(params, "session_id"),
         {:ok, session} <- own_private(session_id, user) do
      name = User.kms_name(user)
      Connections.assertion(name, KMS.path({:person, name}, session.id))
    end
  end

  # What is under this session's prefix. A caller with no object-storage credential
  # cannot list, because a listing is signed against the bucket rather than against a key
  # it does not yet know — so the plane lists on its behalf. It gives away nothing it was
  # not already trusted with: a key is a name, a size and an epoch, and the bytes behind
  # it stay unreadable to everybody here.
  defp handle("session.objects", params, %{user: user}) do
    with {:ok, session_id} <- required_string(params, "session_id"),
         {:ok, session} <- own_or_invited(session_id, user, "get") do
      prefix = "sessions/#{session.id}/"
      under = suffix_of(params["prefix"], prefix)

      case ObjectStore.list(ObjectStore.from_env(), under) do
        {:ok, keys} -> {:ok, %{"session_id" => session.id, "keys" => keys}}
        {:error, reason} -> {:error, Error.new(:internal_error, %{reason: inspect(reason)})}
      end
    end
  end

  # What this device has still to carry out of its owner's erasures, asked when the daemon
  # connects as a pod is told on enrol (Decision 756). The device names itself, as it does
  # in `session.register`: a name rather than something the plane can check, which is all
  # an acknowledgement needs it to be.
  defp handle("session.erasures", params, %{user: user}) do
    with {:ok, device} <- required_string(params, "device") do
      erasures =
        user.subject
        |> Erasure.pending_for_owner(device)
        |> Enum.map(&Map.update!(&1, "erased_at", fn at -> DateTime.to_iso8601(at) end))

      {:ok, %{"erasures" => erasures}}
    end
  end

  # The device has stopped and dropped its copy, so nothing more is coming: the plane
  # deletes every version under the prefix. Only for an erased session of the caller's
  # own, since saying a session is erased is not how one is erased. What the answer says
  # is what happened (Decision 804): how many went, or that they are still going, or
  # `unavailable` with how many the store kept, and then the device is told again.
  defp handle("session.erased", params, %{user: user}) do
    with {:ok, session_id} <- required_string(params, "session_id"),
         {:ok, device} <- required_string(params, "device"),
         {:ok, session} <- own_erased(session_id, user) do
      done = %{"session_id" => session.id, "device" => device}

      case Erasure.device_applied(session, device) do
        {:ok, :deleting} ->
          {:ok, Map.put(done, "deleting", true)}

        {:ok, deleted} ->
          {:ok, Map.merge(done, %{"deleting" => false, "objects_deleted" => deleted})}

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
  end

  # -- sharing, reviewing, firing ---------------------------------------------

  # An owner, or an admin of the session's team — the team admin regardless of whether
  # they could otherwise see it, because the sessions a trigger creates are owned by a
  # principal and a person has to be able to let somebody in. The grant is mirrored in
  # the plane's ACL table, which is what `role_for/2` and the next token read, and pushed
  # to the pod holding the session so a connection already open sees it now.
  defp handle("session.grant", params, %{user: user}) do
    with {:ok, session} <- administered(params["session_id"], user),
         {:ok, subject} <- required_string(params, "subject"),
         :ok <- owner_only(session, subject),
         {:ok, role} <- role_param(params["role"]),
         :ok <- Sensitive.check(session, "grant", %{"subject" => subject, "role" => params["role"]}, user) do
      grant(session, subject, role, user)
    end
  end

  # -- inviting by name (#765) ------------------------------------------------

  # The owner, or an admin of a pod session's team, invites a person the session's profile
  # covers (`Invites.eligible/2`). A pod session's invitation is its grant made visible: the
  # ACL row is written and pushed to the pod, which gives the log its line. A private
  # session's carries where the owner's daemon put its key in the invitee's own slot, once
  # for each key it has been sealed under (`keys`); the plane keeps the paths and cannot
  # read what is there, so a private session is invited from the machine that seals it.
  defp handle("session.invite", params, %{user: user}) do
    with {:ok, session} <- inviting(params["session_id"], user),
         {:ok, name} <- required_string(params, "subject"),
         :ok <- owner_only(session, nil),
         :ok <- Sensitive.check(session, "invite", Map.take(params, ["subject", "role"]), user) do
      invitee = Invites.person(name)

      case invite(session, invitee, params, user) do
        {:ok, _answer} = done ->
          done

        # A private session's key, put in the invitee's slot by its owner's daemon before it
        # asked, is the plane's alone to delete there: refused, the copies go.
        {:error, _refusal} = refused ->
          Invites.discard_copies(session, invitee, params["keys"])
          refused
      end
    end
  end

  # Taking an invitation back ends every route it gave: a pod session's ACL row and the
  # pod's mirror of it, so an open connection is refused at its next command; a private
  # session's copies of its key in that person's slot, and the session is `rekey_due` until
  # its owner's daemon seals what follows under a key they never get.
  defp handle("session.uninvite", params, %{user: user}) do
    with {:ok, session} <- inviting(params["session_id"], user),
         {:ok, name} <- required_string(params, "subject"),
         subject = invited_subject(session, name),
         {:ok, _invite} <- Invites.uninvite(session, subject, user.subject) do
      pushed =
        if session.kind == "private" do
          false
        else
          acl = push_acl_change(session, subject, nil)

          logged =
            announce_invite(session, "session_uninvited", Identity.get_user(subject), nil, user)

          acl and logged
        end

      {:ok,
       %{
         "session_id" => session.id,
         "subject" => subject,
         "rekey_due" => session.kind == "private",
         "pushed" => pushed
       }}
    end
  end

  # Whom a session is shared with by name, to anybody who may see it or is invited into it:
  # everybody present is named.
  defp handle("session.invites", params, %{user: user}) do
    with {:ok, session} <- seen_or_invited(params["session_id"], user) do
      {:ok, %{"session_id" => session.id, "invites" => Invites.rows_of(session.id)}}
    end
  end

  # The invitations to the caller: Mine's and the desktop app's *Invited to you*.
  defp handle("invites.list", _params, %{user: user}) do
    {:ok, %{"invites" => Invites.to(user)}}
  end

  # A picker's prefix search: people who share a team with the caller, and, for a session
  # they may invite into, the people its profile covers. Nobody else.
  defp handle("people.search", params, %{user: user} = context) do
    with {:ok, query} <- required_string(params, "query"),
         {:ok, within} <- searched_within(params, user, context) do
      limit = if is_integer(params["limit"]), do: params["limit"], else: nil
      {:ok, %{"people" => Invites.search(user, query, within, limit)}}
    end
  end

  # The names of the teams granted `profile`: for a person who may run it, or who owns an
  # artifact a session on it published, whose sharing menu offers those teams. Anybody
  # else is told there is no such profile, as for one that is not there.
  defp handle("profile.teams", params, %{user: user}) do
    with {:ok, profile} <- required_string(params, "profile") do
      if profile in granted_profiles(user) or Artifacts.owns_from?(user, profile),
        do: {:ok, %{"profile" => profile, "teams" => Artifacts.profile_teams(profile)}},
        else: {:error, Error.new(:not_found, %{profile: profile})}
    end
  end

  # Where the owner's daemon puts its private session's key for a person it is about to
  # invite: under their own slot at the key manager, with the credential this answer's
  # `grant` is exchanged for, which may create there and may not read. Asked first, so
  # somebody the session may not be shared with is refused before anything is put anywhere,
  # and is given no credential for it.
  defp handle("session.invite_slot", params, %{user: user}) do
    with {:ok, session_id} <- required_string(params, "session_id"),
         {:ok, session} <- own_private(session_id, user),
         {:ok, name} <- required_string(params, "subject"),
         invitee = Invites.person(name),
         :ok <- Invites.eligible(session, invitee),
         {:ok, grant} <- Connections.invite_grant(User.kms_name(invitee), session.id) do
      {:ok,
       %{
         "session_id" => session.id,
         "subject" => invitee.subject,
         "display_name" => invitee.display_name,
         "prefix" => KMS.invited_prefix(User.kms_name(invitee), session.id),
         "key_version" => session.key_version,
         "grant" => grant
       }}
    end
  end

  # What an invitee's daemon reads a private session with: where its owner's daemon put each
  # of the session's keys for this person, and an assertion for their own name at the key
  # manager, whose credential reads their own slot and nobody else's.
  defp handle("session.keys", params, %{user: user}) do
    with {:ok, session_id} <- required_string(params, "session_id"),
         {:ok, session} <- invited_private(session_id, user),
         name = User.kms_name(user),
         {:ok, grant} <- Connections.assertion(name, KMS.invited_prefix(name, session.id)) do
      keys =
        for key <- Invites.keys_for(session.id, user.subject),
            do: %{"key_version" => key.key_version, "slot" => key.slot}

      {:ok,
       Map.merge(grant, %{
         "session_id" => session.id,
         "key_version" => session.key_version,
         "last_seq" => session.last_seq,
         "keys" => keys
       })}
    end
  end

  # The owner's daemon has sealed under a new key, after an invitation was taken back, and
  # put it in the slot of everybody still invited.
  defp handle("session.rekeyed", params, %{user: user}) do
    with {:ok, session_id} <- required_string(params, "session_id"),
         {:ok, session} <- own_private(session_id, user),
         keys = params["keys"] || [],
         {:ok, rekeyed} <- Invites.rekeyed(session, params["key_version"], keys) do
      {:ok, session_json(rekeyed, user)}
    end
  end

  # Anybody who may see the session may say they have looked at it. Reviewing is an
  # acknowledgement rather than a command — it changes nothing the agent will do — and
  # reading is exactly what a viewer is for.
  defp handle("session.review", params, %{user: user}) do
    with {:ok, session} <- visible(params["session_id"], user),
         {:ok, reviewed} <- reviewed(session, user) do
      Triggers.reviewed(session.id, user.subject)

      {:ok, _} =
        Audit.record(user.subject, "session.review", session.id, %{"origin" => session.origin})

      {:ok, session_json(reviewed, user)}
    end
  end

  # As the trigger's principal, or as an admin of its team. The session is created by
  # `Triggers.fire/5` calling back into `session.create` *as the principal*, so every
  # check a principal's own create would meet — grant, budget, agent, terms — is met.
  #
  # A caller may say it is a CI job or a custom integration rather than a bare API call,
  # because that is a distinction only the caller knows and the run is worth labelling
  # with. It may not say it is a schedule, a person's hand or a trigger key: those are
  # vouched for by which door the firing came through, and a source anybody can claim
  # tells a reader nothing.
  defp handle("trigger.fire", params, %{user: user} = context) do
    with {:ok, trigger} <- Triggers.for_caller(params["trigger"], user),
         {:ok, key} <- required_string(params, "idempotency_key"),
         {:ok, source} <- claimed_source(params["source"], context),
         {:ok, event} <- event_param(params["event"]),
         {:ok, fired} <- Triggers.fire(trigger, source, key, event, user.subject) do
      {:ok, Triggers.fired_json(fired)}
    end
  end

  # A person's own triggers, named as `trigger.fire` names one (`trigger`: an id, `name` or
  # `team/name`), within the teams they are in; any other trigger is refused as not theirs.
  defp handle("trigger.own.list", params, %{user: user}) do
    case params["session_id"] do
      nil -> {:ok, Triggers.Own.list(user)}
      id when is_binary(id) -> {:ok, Triggers.Own.list(user, session_id: id)}
      _other -> invalid("session_id is a session's id", field: "session_id")
    end
  end

  defp handle("trigger.own.runs", params, %{user: user}),
    do: Triggers.Own.runs(user, params["trigger"], params["limit"])

  defp handle("trigger.own.put", params, %{user: user}), do: Triggers.Own.put(user, params)

  defp handle("trigger.own.disable", params, %{user: user}),
    do: Triggers.Own.switch(user, params["trigger"], false)

  defp handle("trigger.own.enable", params, %{user: user}),
    do: Triggers.Own.switch(user, params["trigger"], true)

  defp handle("trigger.own.delete", params, %{user: user}),
    do: Triggers.Own.delete(user, params["trigger"])

  defp handle("trigger.own.run", params, %{user: user}),
    do: Triggers.Own.run(user, params["trigger"])

  defp handle("session.open", params, %{user: user}) do
    mode = Map.get(params, "mode", "read")

    with {:ok, session} <- visible(params["session_id"], user),
         {:ok, role} <- role_of(user, session) do
      case mode do
        "activate" -> activate(session, user, role)
        _ -> read(session, user, role)
      end
    end
  end

  # Try again: a session its pods could not wake is tried now, and the wait after starts
  # over, by anybody who may open it (`Sessions.retry/1`). One waiting is admitted at once,
  # as the scaler's pass would admit it; one asleep wakes at its next open. Answered with
  # the row as it is after, its `activation_error` gone if it woke.
  defp handle("session.retry", params, %{user: user}) do
    with {:ok, session} <- visible(params["session_id"], user),
         {:ok, _role} <- role_of(user, session),
         {:ok, again} <- retried(session) do
      if again.state == "pending" and is_nil(again.worker_id), do: admit(again)
      {:ok, session_json(Sessions.get(session.id), user)}
    end
  end

  defp handle("token.mint", params, %{user: user}) do
    with {:ok, session} <- visible(params["session_id"], user),
         {:ok, role} <- role_of(user, session) do
      minted(session, user, role)
    end
  end

  # -- retention --------------------------------------------------------------

  defp handle("session.pin", params, context), do: pin(params, context, true)
  defp handle("session.unpin", params, context), do: pin(params, context, false)

  # `erased` is true once the erasure is final, which is once the plane has destroyed the
  # session's key; until then `state` says `erasure_pending`, and erasing again tries again
  # (Decisions 756 and 811).
  defp handle("session.erase", params, %{user: user}) do
    with {:ok, session} <- visible(params["session_id"], user, :erasing),
         :ok <- must_administer(user, session) do
      case Erasure.erase(session, actor: user.subject, reason: "requested") do
        {:ok, tombstone} ->
          state = Sessions.get(session.id).state

          {:ok,
           %{
             "session_id" => session.id,
             "erased" => state == "erased",
             "state" => state,
             "head_hash" => tombstone.head_hash
           }}

        {:error, reason} ->
          {:error, Error.new(:internal_error, %{reason: inspect(reason)})}
      end
    end
  end

  # -- archiving --------------------------------------------------------------

  # Dormant now rather than at the idle timeout. A pod session's tree, its slot and its
  # budget slice are the plane's to give back, so a worker refuses this method to a session
  # token (PROTOCOL.md §7) and the plane pushes `session.dormant` to the pod instead: the
  # pod seals, uploads the workspace, deletes its own copy and reports its dormancy, which
  # gives back the slot and the slice. The log stays, and the next activating command
  # brings the session back wherever there is room.
  #
  # It is also taken out of the session list for everyone who sees it (`archived`), until
  # `session.unarchive` puts it back; nothing else does, activity included. It still opens
  # for anybody who could open it.
  #
  # The owner's, as pinning and erasing are: it stops a turn for everybody attached, and it
  # takes the session out of the team's list.
  defp handle("session.archive", params, %{user: user}) do
    with {:ok, session} <- visible(params["session_id"], user),
         :ok <- must_administer(user, session),
         {:ok, asleep, pod} <- sleep(session),
         {:ok, archived} <- set_archived(asleep, true, user, pod) do
      {:ok, session_json(archived, user)}
    end
  end

  defp handle("session.unarchive", params, %{user: user}) do
    with {:ok, session} <- visible(params["session_id"], user),
         :ok <- must_administer(user, session),
         {:ok, back} <- set_archived(session, false, user, nil) do
      {:ok, session_json(back, user)}
    end
  end

  # Renaming is its owner's, as pinning is: a title is what the team's listing shows.
  defp handle("session.title.set", params, %{user: user}) do
    with {:ok, session} <- visible(params["session_id"], user),
         :ok <- must_administer(user, session),
         {:ok, title} <- title_for(params["title"]) do
      case Sessions.retitle(session.id, title) do
        {:ok, updated} -> {:ok, session_json(updated, user)}
        {:error, reason} -> {:error, Error.new(:internal_error, %{reason: inspect(reason)})}
      end
    end
  end

  # Given to its team, or taken back to its owner and the people they invited: the owner's
  # alone, an administrator's oversight of every session being a reading one. Invitations
  # stay as they are; the team's rule on steering applies while it is the team's. The pod
  # holding it is told who may now do what, so a connection open on it meets the change at
  # its next command, and gives the log its line.
  defp handle("session.visibility.set", params, %{user: user} = context) do
    with {:ok, session} <- owned_pod_session(params["session_id"], user, context),
         {:ok, visibility} <- visibility_param(params["visibility"]),
         :ok <- if(visibility == "team", do: owner_only(session, nil), else: :ok),
         :ok <- widening(session, visibility, user),
         {:ok, updated} <- give_or_take(session, visibility, user) do
      {:ok, session_json(updated, user)}
    end
  end

  # Marked sensitive by its owner, once and for good: no `false`, from anybody. A dormant
  # session's row is the word, and its next activation carries it; a live one's pod is told.
  defp handle("session.sensitive.set", params, %{user: user} = context) do
    with {:ok, session} <- owned_pod_session(params["session_id"], user, context, "marks it sensitive"),
         :ok <- one_way(params["sensitive"]),
         {:ok, updated} <- Sensitive.mark(session, user) do
      {:ok, session_json(updated, user)}
    end
  end

  # The shares of sensitive sessions waiting on the caller, a team administrator: their
  # teams', oldest first.
  defp handle("session.share_requests", _params, %{user: user}) do
    {:ok, %{"requests" => Enum.map(Sensitive.pending(user), &ShareRequest.json/1)}}
  end

  # A team administrator's answer to one. A yes applies the share as its owner asked it,
  # audited under the owner as it would have been, beside the administrator's answer.
  defp handle("session.share_request.decide", params, %{user: user}) do
    with {:ok, request} <- Sensitive.decide(params["id"], user, params["decision"]) do
      applied =
        if request.state == "approved",
          do: apply_share(request),
          else: {:ok, %{}}

      case applied do
        {:ok, answer} -> {:ok, %{"share_request" => ShareRequest.json(request), "applied" => answer}}
        {:error, _error} = refused -> refused
      end
    end
  end

  # How long it lasts, changed after it started: the owner's alone, as its visibility is,
  # an administrator's part being to erase it instead. A private session's too, whose row
  # is what this plane's sweep reads. The pod holding it is told, for the log's line.
  defp handle("session.lifespan.set", params, %{user: user} = context) do
    with {:ok, session} <- existing(params["session_id"]),
         :ok <- owner_alone(session, user, context, "says how long it lasts"),
         {:ok, lifespan} <- lifespan_param(params["lifespan"], :set),
         {:ok, updated} <- relive(session, lifespan, user) do
      {:ok, session_json(updated, user)}
    end
  end

  # The owner's yes to a trigger the harness proposed in their pod session: made as the
  # team's row under the owner's own principal, from the draft the pod holds, with what the
  # owner changed of its schedule, prompt and budget (`Troupe.Plane.Proposals`). Anybody
  # else is refused as giving the session to the team is.
  defp handle("session.proposal.accept", params, %{user: user} = context) do
    with {:ok, session} <- owned_pod_session(params["session_id"], user, context, "turns on what the harness proposes in it"),
         {:ok, id} <- proposal_id(params["id"]),
         {:ok, edits} <- proposal_edits(params["edits"]),
         {:ok, run_now} <- run_now_param(params["run_now"]) do
      Troupe.Plane.Proposals.accept(user, session, id, edits, run_now)
    end
  end

  # Raised to its channel's current bundle version, by its owner or a holder of the owner
  # role, as archiving is: it changes the session for everybody attached. Never lowered,
  # and never to another version than the current one. The raise is kept on the row until
  # a pod starts the session on it: a dormant session takes it at its next wake; a running
  # one has its tree started again on its pod at once when it is at rest, and when its root
  # next comes to rest when it is not, which is answered `conflict` with what it is doing.
  # On a pod the operator reports behind its profile it is moved to a current pod instead,
  # or waits for a place on one, and the answer's `moved` says so.
  defp handle("session.bundle.raise", params, %{user: user}) do
    with {:ok, session} <- visible(params["session_id"], user),
         :ok <- must_administer(user, session),
         :ok <- raisable(session),
         {:ok, team} <- granted_for_raise(session),
         {:ok, channel, target} <- raise_target(session) do
      raise_to(session, team, channel, target, user)
    end
  end

  # A session parked because its pod would not run it as its agent, moved to one its profile
  # offers now by its owner or a holder of the owner role, as a raise is. It is asleep after,
  # and the next open wakes it as that agent (`Troupe.Plane.Sessions.AgentMove`).
  defp handle("session.agent.set", params, %{user: user}) do
    with {:ok, session} <- visible(params["session_id"], user),
         :ok <- must_administer(user, session),
         {:ok, moved} <- AgentMove.move(session, params["agent"], user.subject, "owner") do
      {:ok, session_json(moved, user)}
    end
  end

  # A repository attached to a pod session, by its owner or a holder of the owner role as a
  # raise is, never by somebody who only steers it: checked as a create checks one, and
  # against the profile's `spec.github` and its cap. Written to the row before the pod is
  # told, so the token the pod asks for is one the row grants; the pod holding the session
  # clones it into `<owner>/<name>` without a restart and tells the agent. A session no pod
  # holds clones it at its next wake. A pod that could not clone it has it taken off the
  # row again, and the refusal says why.
  defp handle("session.repository.add", params, %{user: user}) do
    with {:ok, session} <- visible(params["session_id"], user),
         :ok <- must_administer(user, session),
         :ok <- holds_repositories(session),
         {:ok, entry} <- attachable(params["repository"], session),
         [entry] = attached([entry], user.subject),
         {:ok, updated} <- change_repositories(session, &{:ok, &1 ++ [entry]}),
         {:ok, now} <- tell_pod(updated, "session.repository.add", entry, user) do
      {:ok, _audit} =
        Audit.record(user.subject, "session.repository.add", session.id, %{
          "repository" => GitHub.full(entry),
          "ref" => entry["ref"],
          "path" => entry["path"]
        })

      {:ok, session_json(now, user)}
    end
  end

  # One taken off, by the same people: its directory deleted on the pod and its tokens
  # revoked there, refused while a push or a CI read on it is going (`busy`). The one the
  # session was created on goes only while another remains, since it is the workspace's
  # root and the session's first record.
  defp handle("session.repository.remove", params, %{user: user}) do
    with {:ok, session} <- visible(params["session_id"], user),
         :ok <- must_administer(user, session),
         :ok <- holds_repositories(session),
         {:ok, entry} <- detachable(params["repository"], session),
         {:ok, _told} <- tell_pod(session, "session.repository.remove", entry, user),
         {:ok, now} <-
           change_repositories(session, fn entries ->
             {:ok, Enum.reject(entries, &(GitHub.full(&1) == GitHub.full(entry)))}
           end) do
      {:ok, _audit} =
        Audit.record(user.subject, "session.repository.remove", session.id, %{
          "repository" => GitHub.full(entry),
          "path" => entry["path"]
        })

      {:ok, session_json(now, user)}
    end
  end

  # A session on a computer holds no repository of the plane's, and one nothing starts
  # again has nowhere to clone one.
  defp holds_repositories(%Session{kind: "private"}),
    do:
      {:error,
       Error.new(:conflict, %{
         reason: "a session on a computer works in its own folder, not in a plane's clone"
       })}

  defp holds_repositories(%Session{state: state}) when state in ["read_only", "erasure_pending"],
    do:
      {:error,
       Error.new(:conflict, %{
         reason: "this session is read-only; nothing starts it again",
         state: state
       })}

  defp holds_repositories(%Session{}), do: :ok

  defp attachable(given, session) do
    held = Session.repositories(session)

    case GitHub.attachable(given, held, session.profile, GitHub.Policy.team_of(session)) do
      {:ok, entry} -> {:ok, entry}
      {:error, reason} -> invalid(reason, field: "repository")
    end
  end

  defp detachable(named, session) when is_binary(named) do
    entries = Session.repositories(session)

    case GitHub.held(session, named) do
      {:ok, %{"path" => "."} = entry} when length(entries) > 1 ->
        {:ok, entry}

      {:ok, %{"path" => "."}} when entries != [] ->
        {:error,
         Error.new(:conflict, %{
           reason:
             "#{named} is the repository this session was created on, at the workspace's " <>
               "root; it is taken off only while another remains"
         })}

      {:ok, entry} ->
        {:ok, entry}

      {:error, reason} ->
        invalid(GitHub.explain(reason), field: "repository")
    end
  end

  defp detachable(_named, _session), do: invalid("a repository is owner/name", field: "repository")

  defp change_repositories(session, change) do
    case Sessions.put_repositories(session.id, change) do
      {:ok, updated} -> {:ok, updated}
      {:error, :not_found} -> {:error, Error.new(:not_found, %{session_id: session.id})}
      {:error, reason} -> {:error, Error.new(:internal_error, %{reason: inspect(reason)})}
    end
  end

  # The pod holding the session is told, and waited for: a clone takes as long as git
  # takes. One no pod holds is told nothing; its next activation carries the list.
  defp tell_pod(%Session{state: "active", worker_id: worker_id} = session, method, entry, user)
       when is_binary(worker_id) do
    params = %{
      "session_id" => session.id,
      "epoch" => session.epoch,
      "repository" => Map.delete(entry, "github"),
      "by" => user.subject,
      "by_name" => Map.get(user, :display_name)
    }

    with {:ok, worker} <- worker_of(session) do
      case Router.push(worker, method, params, @clone_ms) do
        {:ok, _answer} -> {:ok, Sessions.get(session.id)}
        {:error, reason} -> pod_refused(session, method, entry, reason)
      end
    end
  end

  defp tell_pod(session, _method, _entry, _user), do: {:ok, session}

  defp pod_refused(session, "session.repository.add", entry, reason) do
    {:ok, _row} =
      Sessions.put_repositories(session.id, fn entries ->
        {:ok, Enum.reject(entries, &(GitHub.full(&1) == GitHub.full(entry)))}
      end)

    {:error,
     Error.new(:unavailable, %{
       reason: "the pod could not clone #{GitHub.full(entry)}: #{pod_reason(reason)}",
       repository: GitHub.full(entry)
     })}
  end

  defp pod_refused(_session, _method, entry, %Error{data: %{"reason" => "busy"} = data}) do
    {:error,
     Error.new(:conflict, %{
       reason: "busy",
       detail: data["detail"] || "#{GitHub.full(entry)} has a push or a CI read going",
       repository: GitHub.full(entry)
     })}
  end

  defp pod_refused(_session, _method, entry, reason) do
    {:error,
     Error.new(:unavailable, %{
       reason: "the pod did not take #{GitHub.full(entry)} off: #{pod_reason(reason)}",
       repository: GitHub.full(entry)
     })}
  end

  defp pod_reason(%Error{data: %{"detail" => detail}}) when is_binary(detail), do: detail
  defp pod_reason(%Error{data: %{"reason" => reason}}) when is_binary(reason), do: reason
  defp pod_reason(%Error{message: message}), do: message
  defp pod_reason(reason), do: inspect(reason)

  defp pin(params, %{user: user}, pinned?) do
    with {:ok, session} <- visible(params["session_id"], user),
         :ok <- must_administer(user, session),
         :ok <- pins_allowed(session, pinned?) do
      case Sessions.pin(session.id, pinned?, user.subject) do
        {:ok, updated} -> {:ok, session_json(updated, user)}
        {:error, reason} -> {:error, Error.new(:internal_error, %{reason: inspect(reason)})}
      end
    end
  end

  # Pinning is bounded by the team's setting, resolved through the ladder so that a platform
  # that has turned pins off has turned them off for every team. Taking a pin off is always
  # allowed: one made before the setting went off must be removable. A platform
  # administrator is held to the same rule, as the share refusals hold them.
  defp pins_allowed(_session, false), do: :ok

  defp pins_allowed(session, true) do
    case team_of(session) do
      nil ->
        :ok

      team ->
        if Ladder.resolve(team).pins_allowed do
          :ok
        else
          {:error,
           Error.new(:forbidden, %{
             reason:
               "this team does not allow pinning a session (the setting pins_allowed is off); " <>
                 "a session already pinned can still be unpinned"
           })}
        end
    end
  end

  # The owner's pod session. Anybody else who may see it, a platform administrator among
  # them, is refused saying whose it is to change; to anybody who may not, it is not there.
  defp owned_pod_session(session_id, user, context, what \\ "gives it to the team or takes it back") do
    with {:ok, session} <- existing(session_id),
         :ok <- owner_alone(session, user, context, what) do
      if session.kind == "private",
        do:
          {:error,
           Error.new(:conflict, %{
             reason: "a private session is sealed on its owner's machine and is never a team's"
           })},
        else: {:ok, session}
    end
  end

  defp existing(nil), do: {:error, Error.new(:invalid_params, %{missing: "session_id"})}

  defp existing(session_id) do
    case Sessions.get(session_id) do
      nil -> {:error, Error.new(:not_found, %{session_id: session_id})}
      %Session{state: state} when state in ["erased", "erasure_pending"] -> {:error, gone(session_id)}
      session -> {:ok, session}
    end
  end

  defp owner_alone(%Session{owner_subject: subject}, %User{subject: subject}, _context, _what), do: :ok

  defp owner_alone(session, user, context, what) do
    if Map.get(context, :platform_admin?, false) or Sessions.role_for(user, session) do
      {:error,
       Error.new(:forbidden, %{
         required_role: "owner",
         reason: "only the session's owner #{what}"
       })}
    else
      {:error, Error.new(:not_found, %{session_id: session.id})}
    end
  end

  defp proposal_id(id) when is_binary(id) and id != "", do: {:ok, id}
  defp proposal_id(_other), do: invalid("id is the proposal's, such as proposal-1")

  defp proposal_edits(nil), do: {:ok, %{}}
  defp proposal_edits(%{} = edits), do: {:ok, Map.take(edits, ~w(cron prompt_template budget_micros))}
  defp proposal_edits(_other), do: invalid("edits is an object of cron, prompt_template and budget_micros")

  defp run_now_param(nil), do: {:ok, false}
  defp run_now_param(run_now) when is_boolean(run_now), do: {:ok, run_now}

  defp run_now_param(_other),
    do: {:error, Error.new(:invalid_params, %{field: "run_now", reason: "run_now is true or false"})}

  defp visibility_param(visibility) when visibility in ["team", "private"], do: {:ok, visibility}
  defp visibility_param(_other), do: invalid("visibility is team or private")

  # How long a session lasts, at its creation (absent is normal) and when its owner changes it.
  defp lifespan_param(nil, :create), do: {:ok, "normal"}

  defp lifespan_param(lifespan, _when) do
    if lifespan in Session.lifespans(),
      do: {:ok, lifespan},
      else: invalid("lifespan is throwaway, normal or persistent", field: "lifespan")
  end

  # Already so: the row, and nothing written.
  defp relive(%Session{lifespan: lifespan} = session, lifespan, _user), do: {:ok, session}

  defp relive(session, lifespan, user) do
    case Sessions.set_lifespan(session.id, lifespan) do
      {:ok, updated} ->
        {:ok, _audit} =
          Audit.record(user.subject, "session.lifespan.set", session.id, %{
            "from" => session.lifespan,
            "to" => lifespan
          })

        tell_pod_lifespan(updated, session.lifespan, user)
        {:ok, updated}

      {:error, reason} ->
        {:error, Error.new(:internal_error, %{reason: inspect(reason)})}
    end
  end

  # Best effort, as the visibility's push is: a dormant session or a private one has no pod
  # here, and its row is the record.
  defp tell_pod_lifespan(%Session{worker_id: nil}, _from, _user), do: :ok

  defp tell_pod_lifespan(session, from, user) do
    case Fleet.get_worker(session.worker_id) do
      nil ->
        :ok

      worker ->
        Router.push(worker, "lifespan.changed", %{
          "session_id" => session.id,
          "from" => from,
          "to" => session.lifespan,
          "actor" => user.subject
        })

        :ok
    end
  end

  # Given to the team where only its owner and the people invited read it: beyond its
  # present readers, which a sensitive session's profile may refuse or hold for a team
  # administrator's yes. Taking it back is never refused.
  defp widening(%Session{visibility: "team"}, _visibility, _user), do: :ok

  defp widening(session, "team", user),
    do: Sensitive.check(session, "visibility", %{"visibility" => "team"}, user)

  defp widening(_session, _visibility, _user), do: :ok

  # A sibling or a fork of a sensitive session is sensitive as its parent is: a sibling's
  # prompt is the parent agent's words, and a fork carries its parent's history.
  defp marked(session, sensitive?, parent, user) do
    cond do
      Sensitive.sensitive?(parent) -> Sensitive.inherit(session, parent)
      sensitive? -> Sensitive.mark(session, user)
      true -> {:ok, session}
    end
  end

  defp sensitive_param(nil), do: {:ok, false}
  defp sensitive_param(value) when is_boolean(value), do: {:ok, value}
  defp sensitive_param(_other), do: invalid("sensitive is true or false", field: "sensitive")

  defp one_way(true), do: :ok

  defp one_way(false),
    do:
      invalid(
        "nothing clears a sensitive session's mark, not its owner and not an administrator: " <>
          "it is sensitive until it is erased",
        field: "sensitive"
      )

  defp one_way(_other), do: invalid("sensitive is true", field: "sensitive")

  # A held share, applied as its owner asked it once a team administrator said yes.
  defp apply_share(request) do
    with %Session{} = session <- Sessions.get(request.session_id) || {:error, gone(request.session_id)},
         %User{} = owner <- Identity.get_user(request.requested_by) || {:error, gone_owner()} do
      applied(request.kind, request.params, session, owner)
    end
  end

  defp applied("visibility", _params, session, owner) do
    with {:ok, updated} <- give_or_take(session, "team", owner), do: {:ok, session_json(updated, owner)}
  end

  defp applied("invite", params, session, owner),
    do: invite(session, Invites.person(params["subject"]), params, owner)

  defp applied("grant", params, session, owner) do
    with {:ok, role} <- role_param(params["role"]), do: grant(session, params["subject"], role, owner)
  end

  defp applied("artifact", %{"access" => access} = params, _session, owner) when is_map(access),
    do: Artifacts.set_access(params["artifact"], owner, access, sensitive: :approved)

  defp applied("artifact", %{"person" => person} = params, _session, owner),
    do: Artifacts.share(params["artifact"], owner, %{"person" => person, "role" => params["role"]}, sensitive: :approved)

  defp applied("artifact", params, _session, owner) do
    moved = %{"id" => params["artifact"], "visibility" => params["visibility"], "base" => params["base"]}
    Artifacts.put(owner, Map.reject(moved, fn {_k, v} -> is_nil(v) end), sensitive: :approved)
  end

  defp gone_owner,
    do: Error.new(:conflict, %{reason: "the person who asked for this share is no longer here"})

  # The grant, written and pushed: by whoever may grant, or by a team administrator's yes
  # to a sensitive session's owner's request, as that owner.
  defp grant(session, subject, role, user) do
    case Sessions.grant_access(session.id, subject, role, user.subject) do
      {:ok, acl} ->
        {:ok,
         %{
           "session_id" => session.id,
           "subject" => acl.subject,
           "role" => acl.role,
           "granted_by" => acl.granted_by,
           "pushed" => push_acl(session, acl)
         }}

      {:error, changeset} ->
        {:error, Error.new(:invalid_params, %{reason: inspect(changeset.errors)})}
    end
  end

  defp give_or_take(%Session{visibility: visibility} = session, visibility, _user),
    do: {:ok, session}

  defp give_or_take(%Session{team_id: nil}, "team", _user) do
    {:error, Error.new(:conflict, %{reason: "this session has no team to give it to"})}
  end

  defp give_or_take(session, visibility, user) do
    case Sessions.set_visibility(session.id, visibility) do
      {:ok, updated} ->
        {:ok, _audit} =
          Audit.record(user.subject, "session.visibility.set", session.id, %{
            "from" => session.visibility,
            "to" => visibility
          })

        tell_pod_visibility(updated, user)
        {:ok, updated}

      {:error, reason} ->
        {:error, Error.new(:internal_error, %{reason: inspect(reason)})}
    end
  end

  # Best effort, as an invitation's push is: a dormant session has no pod, the row is the
  # record, and the next token anybody is minted reads it. Every member of the team is told
  # at the role they hold now, the stronger of an invitation and the team's, or refused.
  defp tell_pod_visibility(%Session{worker_id: nil}, _user), do: :ok

  defp tell_pod_visibility(session, user) do
    case Fleet.get_worker(session.worker_id) do
      nil ->
        :ok

      worker ->
        changes =
          for member <- team_members(session), member.subject != session.owner_subject do
            role = member |> Sessions.role_for(session) |> role_name()
            %{"session_id" => session.id, "subject" => member.subject, "role" => role}
          end

        if changes != [], do: Router.push(worker, "acl.changed", %{"changes" => changes})

        Router.push(worker, "visibility.changed", %{
          "session_id" => session.id,
          "visibility" => session.visibility,
          "by" => user.subject,
          "by_name" => Map.get(user, :display_name)
        })

        :ok
    end
  end

  defp team_members(session) do
    case team_of(session) do
      nil -> []
      team -> Identity.members_of_team(team)
    end
  end

  # Already on it: the row, and nothing written. The same number on another channel is
  # another version.
  defp raise_to(%Session{bundle_version: version, bundle_channel: pinned} = session, _team, channel, %{version: version}, user)
       when is_nil(pinned) or pinned == channel,
       do: {:ok, session_json(session, user)}

  defp raise_to(session, team, channel, target, user) do
    with :ok <- agent_on(session, team, channel, target),
         {:ok, owed} <- owe_raise(session, target, user) do
      {answer, moved} = raise_now(owed, team, target, user)
      :ok = record_raise(session, target, user, moved)
      answer
    end
  end

  defp raisable(%Session{kind: "private"}) do
    {:error,
     Error.new(:conflict, %{
       reason: "a session on a computer has no bundle: its agents are its machine's own"
     })}
  end

  defp raisable(%Session{state: "pending"}) do
    {:error,
     Error.new(:conflict, %{
       reason: "this session has not started on the platform yet",
       state: "pending"
     })}
  end

  defp raisable(%Session{state: "read_only"}) do
    {:error,
     Error.new(:conflict, %{
       reason: "this session is read-only; nothing starts it again",
       state: "read_only"
     })}
  end

  defp raisable(%Session{}), do: :ok

  # A raise is a start on the new version, and nothing starts on a grant that has gone.
  defp granted_for_raise(session) do
    case still_granted(session) do
      {:ok, team} -> {:ok, team}
      {:error, _no_grant_or_team} -> may_wake(session)
    end
  end

  defp raise_target(session) do
    case Fleet.get_profile(session.profile) do
      nil ->
        {:error,
         Error.new(:conflict, %{
           reason: "this plane has no record of #{session.profile}, so nothing is published for it",
           profile: session.profile
         })}

      %{config_bundle_channel: channel} ->
        case Bundles.current(channel) do
          nil ->
            {:error,
             Error.new(:conflict, %{
               reason: "nothing is published on #{channel}",
               channel: channel
             })}

          bundle ->
            {:ok, channel, bundle}
        end
    end
  end

  # The agent the session runs as must be one the target offers under the team's grant, as
  # a create checks it: otherwise its next start would be refused and the session parked.
  defp agent_on(session, team, channel, target) do
    agent = run_as(session, team)
    entitlements = Identity.entitlements_for(team, session.profile)
    %{agents: agents} = ProfileView.offering_at(session.profile, target.version, entitlements)

    if agent in agents do
      :ok
    else
      {:error,
       Error.new(:invalid_params, %{
         field: "agent",
         agent: agent,
         reason: "v#{target.version} of #{channel} does not offer #{agent}, which this session runs as",
         agents: agents
       })}
    end
  end

  defp owe_raise(session, target, user) do
    case Sessions.owe_raise(session.id, target.version, user.subject) do
      {:ok, owed} -> {:ok, owed}
      {:error, reason} -> {:error, Error.new(:internal_error, %{reason: inspect(reason)})}
    end
  end

  # One audit row, whatever the pod answered: the raise is owed from here on. A raise that
  # moved the session says from which pod and to which, by worker id; none, while it waits.
  defp record_raise(session, target, user, moved) do
    {:ok, _audit} =
      Audit.record(
        user.subject,
        "session.bundle.raise",
        session.id,
        Map.merge(%{"from" => session.bundle_version, "to" => target.version}, moved)
      )

    :ok
  end

  # A session no pod holds takes the raise at its next wake, which is the row's to say. One
  # on a pod the operator reports behind its profile is moved to a current pod; one on a
  # current pod is started again where it is. The answer, and what the audit row adds.
  defp raise_now(%Session{state: "active", worker_id: worker_id} = session, team, target, user)
       when is_binary(worker_id) do
    case worker_of(session) do
      {:ok, %Worker{upgrade_pending: true} = worker} -> raise_by_moving(session, worker, target, user)
      {:ok, worker} -> {restart_in_place(session, worker, team, target, user), %{}}
      {:error, _gone} = refused -> {refused, %{}}
    end
  end

  defp raise_now(session, _team, _target, user), do: {{:ok, session_json(session, user)}, %{}}

  # The pod runs an older revision of the profile than the cluster has, and a tree started
  # again there would still lack what the new one gives, an MCP server's identity among
  # them. So the session is put to sleep there and woken on a pod on the current revision,
  # the move a drain makes; with none that has room it waits for a place, and the raise
  # lands when it wakes. While its agent works it is kept, and the pod's report that the
  # session is at rest moves it then (`at_rest/2`), as a restart in place waits for rest.
  defp raise_by_moving(%Session{status: status}, _worker, target, _user) when status in @working do
    kept =
      Error.new(:conflict, %{
        reason:
          "the agent is working; the session moves to a current pod with v#{target.version} " <>
            "when it is done",
        status: status,
        raise_to: target.version
      })

    {{:error, kept}, %{}}
  end

  defp raise_by_moving(session, worker, target, user) do
    case move_to_current(session, worker) do
      {:error, _refused} = refused ->
        {refused, %{}}

      {_whose, moved} ->
        to = moved_to(moved)

        said = %{
          "from" => worker.pod_name,
          "to" => to && to.pod_name,
          "reason" => moved_words(moved, session.profile, target.version)
        }

        answer = moved |> moved_row() |> session_json(user) |> Map.put("moved", said)
        {{:ok, answer}, %{"moved_from" => worker.id, "moved_to" => to && to.id}}
    end
  end

  # Put to sleep on the pod behind, then woken as an open wakes it, which for a session owed
  # a raise takes only a current pod. `{:moved, row, worker}`, `{:waiting, row}`, or
  # `{:asleep, row, why}` where the wake was refused (the profile at its ceiling, the team's
  # budget spent): the raise stays owed and lands at its next wake. Tagged `:ours` where
  # this took the wake, `:theirs` where an open or another move took it first.
  defp move_to_current(session, worker) do
    with {:ok, _slept} <- put_to_sleep(worker, session) do
      case Sessions.activate(session.id) do
        {:ok, bumped} -> tagged_move(:ours, woken_elsewhere(bumped))
        {:error, :not_dormant} -> tagged_move(:theirs, where_now(session.id, worker))
        {:error, reason} -> {:error, Error.new(:not_found, %{reason: inspect(reason)})}
      end
    end
  end

  defp tagged_move(_whose, {:error, _refused} = refused), do: refused
  defp tagged_move(whose, moved), do: {whose, moved}

  defp woken_elsewhere(bumped) do
    case wake_on_a_pod(bumped) do
      {:woken, restored, to} -> {:moved, restored, to}
      {:ok, _waiting} -> where_now(bumped.id, nil)
      {:error, %Error{data: data}} -> {:asleep, Sessions.get(bumped.id), reason_of(data)}
    end
  end

  defp reason_of(%{reason: reason}), do: reason
  defp reason_of(%{"reason" => reason}), do: reason
  defp reason_of(_data), do: nil

  # Somebody else's open won the wake, or the pod did not let the session go: the row says
  # which.
  defp where_now(session_id, from) do
    from_id = from && from.id

    case Sessions.get(session_id) do
      %Session{state: "pending"} = row ->
        {:waiting, row}

      %Session{state: "active", worker_id: to} = row when is_binary(to) and to != from_id ->
        {:moved, row, Fleet.get_worker(to)}

      %Session{state: "active"} ->
        {:error, Error.new(:unavailable, %{reason: "the pod did not put the session to sleep"})}

      %Session{} = row ->
        {:asleep, row, nil}

      nil ->
        {:error, gone(session_id)}
    end
  end

  defp moved_row({:moved, row, _to}), do: row
  defp moved_row({:waiting, row}), do: row
  defp moved_row({:asleep, row, _why}), do: row

  defp moved_to({:moved, _row, to}), do: to
  defp moved_to(_waiting_or_asleep), do: nil

  defp moved_words({:moved, _row, _to}, profile, version),
    do:
      "its pod ran an older revision of #{profile}, so the session moved to a current pod " <>
        "and runs v#{version} there"

  defp moved_words({:waiting, _row}, profile, version),
    do:
      "its pod ran an older revision of #{profile} and no current pod has room: the session " <>
        "waits for a free place in #{profile}, and runs v#{version} when it wakes there"

  defp moved_words({:asleep, _row, why}, profile, version) do
    because = if is_binary(why), do: " (#{why})", else: ""

    "its pod ran an older revision of #{profile} and the session could not wake on a current " <>
      "pod#{because}: it is asleep, and runs v#{version} when it next wakes on one"
  end

  @doc """
  A pod's report that a session is at rest. For one owed a raise on a pod the operator
  reports behind its profile, whose raise was kept while its agent worked, the session is
  moved to a current pod now, as the raise would have moved it at rest, off the caller's
  process; one audit row `session.moved`, by who raised it, from and to by worker id.
  Anything else is left as it is.
  """
  @spec at_rest(String.t(), Ecto.UUID.t()) :: :ok
  def at_rest(session_id, worker_id) do
    with %Session{state: "active", worker_id: ^worker_id, bundle_raise_to: to} = session
         when is_integer(to) <- Sessions.get(session_id),
         %Worker{upgrade_pending: true} = worker <- Fleet.get_worker(worker_id) do
      {:ok, _pid} = Task.start(fn -> move_at_rest(session, worker) end)
    end

    :ok
  end

  defp move_at_rest(session, worker) do
    case move_to_current(session, worker) do
      {:error, %Error{} = refused} ->
        Logger.warning(
          "troupe plane: #{session.id} was not moved off #{worker.pod_name}: #{reason_of(refused.data)}"
        )

      # Woken by somebody else first, who placed it as a session owed a raise is placed.
      {:theirs, _moved} ->
        :ok

      {:ours, moved} ->
        to = moved_to(moved)

        {:ok, _audit} =
          Audit.record(session.bundle_raise_by || "system:plane", "session.moved", session.id, %{
            "from" => worker.id,
            "to" => to && to.id,
            "raised_to" => session.bundle_raise_to
          })
    end
  end

  defp restart_in_place(session, worker, team, target, user) do
    with {:ok, params} <- restart_params(session, team) do
      case Router.push(worker, "session.restart", params, @archive_ms) do
        {:ok, %{"restarted" => true}} ->
          {:ok, pinned} = Sessions.pin_bundle(session.id, target.version, target.channel)
          {:ok, session_json(pinned, user)}

        {:ok, %{"pending" => true} = pending} ->
          {:error,
           Error.new(:conflict, %{
             reason: "the agent is working; the session moves to v#{target.version} when it is done",
             status: pending["status"],
             raise_to: target.version
           })}

        {:error, reason} ->
          {:error,
           Error.new(:unavailable, %{
             reason: "the pod did not start the session again; it moves to v#{target.version} at its next wake",
             raise_to: target.version,
             detail: inspect(reason)
           })}
      end
    end
  end

  # What an activation carries that a raise reads again, the pin the raise moves it to among
  # them; the epoch, the placement and the budget slice stay as they are.
  defp restart_params(session, team) do
    with {:ok, bundle} <- bundle_params(session) do
      params =
        %{
          "session_id" => session.id,
          "epoch" => session.epoch,
          "profile" => session.profile,
          "agent" => run_as(session, team),
          "entitlements" => entitlement_set(session, team)
        }
        |> Map.merge(bundle)
        |> Map.merge(memory_params(session, team))

      {:ok, params}
    end
  end

  # One audit row each way; an archive that put a pod's session to sleep names the pod.
  defp set_archived(session, archived?, user, pod) do
    case Sessions.archive(session.id, archived?, user.subject) do
      {:ok, updated} ->
        action = if archived?, do: "session.archive", else: "session.unarchive"
        detail = if pod, do: %{"pod" => pod}, else: %{}
        {:ok, _audit} = Audit.record(user.subject, action, session.id, detail)
        {:ok, updated}

      {:error, :not_found} ->
        {:error, Error.new(:not_found, %{kind: "session", id: session.id})}

      {:error, reason} ->
        {:error, Error.new(:internal_error, %{reason: inspect(reason)})}
    end
  end

  defp sleep(%Session{state: "active", worker_id: worker_id} = session)
       when is_binary(worker_id) do
    with {:ok, worker} <- worker_of(session),
         {:ok, _slept} <- put_to_sleep(worker, session) do
      {:ok, Sessions.get(session.id), worker.pod_name}
    end
  end

  # Nothing is running, and asking twice is what a retry does.
  defp sleep(%Session{state: state} = session) when state in ["dormant", "read_only"],
    do: {:ok, session, nil}

  # Waiting for room, or between the epoch bump and its placement: there is no pod to tell.
  defp sleep(%Session{} = session) do
    {:error,
     Error.new(:conflict, %{reason: "this session has not started on the platform yet", state: session.state})}
  end

  # The pod reports its dormancy down the control channel before it answers, so the row
  # is normally dormant by now. One that still names this pod at this epoch is a session
  # whose tree the pod no longer has — it stopped without saying so — and it is given back
  # the way a lost pod's are.
  defp put_to_sleep(worker, session) do
    case Router.push(worker, "session.dormant", %{"session_id" => session.id}, @archive_ms) do
      {:ok, slept} ->
        if still_on?(session, worker), do: Drain.strand(worker, session.id)
        {:ok, slept}

      {:error, reason} ->
        {:error,
         Error.new(:unavailable, %{
           reason: "the pod did not put the session to sleep",
           detail: inspect(reason)
         })}
    end
  end

  defp still_on?(%Session{id: id, epoch: epoch}, %{id: worker_id}) do
    match?(%Session{state: "active", worker_id: ^worker_id, epoch: ^epoch}, Sessions.get(id))
  end

  # The agent a session starts as must be a primary the pinned bundle defines or a
  # built-in one *and* one the team is entitled to, checked here against the same
  # version `create_row` pins: a name the pod would fail to load, or one the grant does
  # not give, is refused with the names it could have had, rather than placed, budgeted
  # and then failed on the pod.
  #
  # None named is the profile's default, resolved here and kept on the row, so the agent a
  # session runs as is one the profile offers and every later activation sends the same
  # one: a pod left to choose takes its own default, `build`, whatever the profile offers.
  # A profile that offers no primary at all is refused here, as its pod would refuse it.
  defp agent_for(profile, team, nil) do
    %{agents: agents} = offering(profile, Identity.entitlements_for(team, profile))

    case default_agent(agents) do
      nil ->
        {:error,
         Error.new(:invalid_params, %{
           field: "agent",
           reason: "#{profile} offers no agent a session can start as",
           agents: []
         })}

      agent ->
        {:ok, agent}
    end
  end

  # A function agent is no session's agent: the harness starts it for its one job, so a
  # create naming one is told what it is for rather than that it does not exist.
  defp agent_for(profile, team, agent) when is_binary(agent) do
    offering = offering(profile, Identity.entitlements_for(team, profile))
    %{agents: agents} = offering

    cond do
      agent in agents ->
        {:ok, agent}

      agent in Map.get(offering, :functions, []) ->
        {:error,
         Error.new(:invalid_params, %{
           reason: AgentDefinition.function_refusal(agent),
           agents: agents
         })}

      true ->
        {:error,
         Error.new(:invalid_params, %{
           field: "agent",
           agent: agent,
           reason: "no primary agent named #{agent}",
           agents: agents
         })}
    end
  end

  defp agent_for(_profile, _team, other) do
    {:error, Error.new(:invalid_params, %{reason: "agent is a name", agent: other})}
  end

  @doc """
  The profile's default among the agents it offers: `build` where it is one, as it always
  was, else the first, the bundle's own first primary; `nil` where it offers none. An
  administrator's reading of a session's access runs it as this where the row names none,
  as an activation would.
  """
  @spec default_agent([String.t()]) :: String.t() | nil
  def default_agent(agents) do
    if "build" in agents, do: "build", else: List.first(agents)
  end

  # The agent an activation sends: the one on the row, what the session was created as or
  # last switched to, or the profile's default for a row from before the plane resolved one
  # at create time. Never left to the pod, whose own default is `build`.
  defp run_as(%Session{agent: agent}, _team) when is_binary(agent), do: agent

  defp run_as(%Session{} = session, team) do
    entitlements = if team, do: Identity.entitlements_for(team, session.profile), else: []
    %{agents: agents} = pinned_offering(session, entitlements)
    default_agent(agents)
  end

  # A session its pod will not run as its agent, because the profile's rule or a grant took
  # the agent away since the plane chose it: parked read-only with why on its row, as one
  # whose workspace is gone is. Trying it again every tick, or at every message, would meet
  # the same refusal and only climb its epoch.
  #
  # A session that never ran keeps the prompt it waited with: its owner can move it to
  # another agent, and it starts on that one with the person's own words. Every other
  # parking drops it, because nothing starts those again.
  defp park_refused(session) do
    Drain.park(session, keep_prompt: true)
    Sessions.put_status(session.id, %{"failed_reason" => "agent_not_here"})
  end

  defp agent_refusal(session, agent) do
    Error.new(:forbidden, %{
      reason:
        "#{agent || "its agent"} is not an agent on #{session.profile}, " <>
          "so this session cannot run there; it is read-only now",
      agent: agent,
      session_id: session.id
    })
  end

  # The first input, sent by the plane so a session with nobody attached still does its
  # first turn. Never stored here — it is session content — and bounded, because it is
  # the one piece of content the control channel carries.
  defp prompt_for(nil), do: {:ok, nil}

  defp prompt_for(prompt) when is_binary(prompt) and byte_size(prompt) <= @max_prompt_bytes do
    {:ok, prompt}
  end

  defp prompt_for(prompt) when is_binary(prompt) do
    {:error, Error.new(:payload_too_large, %{field: "prompt", limit: @max_prompt_bytes})}
  end

  defp prompt_for(_other), do: invalid("prompt is a string")

  # What the session is allowed. Validated key by key rather than passed through,
  # because the worker applies these as configuration and a misspelt key would be a cap
  # that silently did not apply. `approvals` defaults to `wait`; there is no `auto`, since
  # an unattended session that approves its own shell commands is the thing this design
  # refuses — a trigger that needs none gets a profile whose definition says so.
  defp terms_for(nil, _team, _subject, _profile), do: {:ok, %{"approvals" => "wait"}}

  defp terms_for(%{} = terms, team, subject, profile) do
    with :ok <- only_keys(terms, @term_keys, "terms"),
         :ok <- in_range(terms, "budget_micros", 1, nil),
         :ok <- in_range(terms, "max_turns", 1, 500),
         :ok <- in_range(terms, "max_input_tokens", 10_000, 100_000_000),
         :ok <- in_range(terms, "max_output_tokens", 1_000, 10_000_000),
         :ok <- in_range(terms, "wall_clock_seconds", 60, 86_400),
         :ok <- one_of(terms, "approvals", ~w(wait deny)),
         nil <- Triggers.allow_problem(terms["allow"]) do
      cap_budget(Map.put_new(terms, "approvals", "wait"), team, subject, profile)
    else
      reason when is_binary(reason) -> invalid(reason, field: "terms.allow")
      refused -> refused
    end
  end

  defp terms_for(_other, _team, _subject, _profile), do: invalid("terms is an object")

  # The bottom rung of the ladder: a session's slice is trimmed to the least any ceiling
  # above it has left, rather than refused — a nightly trigger near the end of a budget
  # period should run on the remainder, and the pod stops it when that is spent.
  #
  # Every ceiling, not only the team's. A slice trimmed to what the team has left and
  # then refused by the person's cap a line later would be a refusal the caller could
  # have been spared, and one that said the wrong thing about why.
  defp cap_budget(%{"budget_micros" => asked} = terms, team, subject, profile) do
    case tightest_remaining(team, subject, profile) do
      :unlimited ->
        {:ok, terms}

      {_scope, remaining} when remaining > 0 ->
        {:ok, Map.put(terms, "budget_micros", min(asked, remaining))}

      {scope, _none} ->
        {:error, nothing_left(team, scope, profile)}
    end
  end

  defp cap_budget(terms, _team, _subject, _profile), do: {:ok, terms}

  # Narrowest first, so a tie between two ceilings with the same remainder is reported
  # as the closer of the two — which is the one the caller can act on.
  defp tightest_remaining(team, subject, profile) do
    team
    |> Budget.ceilings(subject, profile)
    |> Enum.reject(&(&1.remaining_micros == :unlimited))
    |> Enum.min_by(& &1.remaining_micros, fn -> nil end)
    |> case do
      nil -> :unlimited
      ceiling -> {ceiling[:bound_by] || ceiling.scope, ceiling.remaining_micros}
    end
  end

  defp nothing_left(team, scope, profile) do
    Error.new(
      :budget_exhausted,
      %{scope: scope, team: team && team.name, reason: "nothing left to reserve"}
      |> naming_profile(scope, profile)
    )
  end

  # A refusal by a profile's own ceiling names the profile and says so in words: the person
  # refused can start the session on another profile, which a team's refusal would not
  # have told them.
  defp naming_profile(data, :profile, profile) do
    Map.merge(data, %{
      profile: profile,
      reason: "#{profile}'s monthly budget has nothing left this month"
    })
  end

  defp naming_profile(data, _scope, _profile), do: data

  # What started this session: a person by default, a trigger or an A2A caller when they
  # say so. Recorded on the row and passed to the pod for `session_created`, so the
  # listing and the transcript agree about it.
  defp origin_for(nil), do: {:ok, %{"kind" => "user"}}

  defp origin_for(%{} = origin) do
    kind = Map.get(origin, "kind", "user")

    cond do
      kind not in Session.origins() ->
        invalid("origin.kind is one of #{Enum.join(Session.origins(), ", ")}")

      byte_size(Jason.encode!(origin)) > @max_origin_bytes ->
        {:error, Error.new(:payload_too_large, %{field: "origin", limit: @max_origin_bytes})}

      true ->
        {:ok, Map.put(origin, "kind", kind)}
    end
  end

  defp origin_for(_other), do: invalid("origin is an object")

  defp only_keys(map, allowed, name) do
    case Map.keys(map) -- allowed do
      [] -> :ok
      unknown -> invalid("#{name} takes #{Enum.join(allowed, ", ")}", unknown: unknown)
    end
  end

  defp in_range(map, key, low, high) do
    case Map.fetch(map, key) do
      :error ->
        :ok

      {:ok, value} when is_integer(value) and value >= low and (is_nil(high) or value <= high) ->
        :ok

      {:ok, _} ->
        invalid("#{key} is an integer from #{low}#{if high, do: " to #{high}", else: ""}")
    end
  end

  defp one_of(map, key, choices) do
    case Map.fetch(map, key) do
      :error ->
        :ok

      {:ok, value} ->
        if value in choices,
          do: :ok,
          else: invalid("#{key} is one of #{Enum.join(choices, ", ")}")
    end
  end

  defp invalid(reason, extra \\ []) do
    {:error, Error.new(:invalid_params, Map.merge(%{reason: reason}, Map.new(extra)))}
  end

  # The organisation's name as its plane is called, for a client to say "Everyone at <name>".
  defp organisation,
    do: %{"name" => Application.get_env(:troupe_plane, :oidc, [])[:plane_name] || "troupe"}

  # A document of `me.memory`'s with its entries: the organisation's, a team of the caller's
  # by name, or their own.
  defp with_entries(%{"scope" => scope} = document, user) do
    owner =
      case scope do
        "organisation" -> :organisation
        "user" -> if is_binary(user.id), do: user
        "team" -> Enum.find(Identity.teams_for(user), &(&1.name == document["name"]))
        _other -> nil
      end

    entries = if owner && Memory.current(owner), do: InEffect.entries(owner), else: []
    Map.put(document, "entries", entries)
  end

  defp effect_team(user, name) when is_nil(name) or is_binary(name) do
    case InEffect.team_of(user, name) do
      {:ok, team} ->
        {:ok, team}

      {:error, :not_found} ->
        {:error,
         Error.new(:not_found, %{team: name, reason: "you are in no team called #{name}"})}
    end
  end

  defp effect_team(_user, _name), do: invalid("team is a team's name", field: "team")

  defp effect_profile(_user, _team, nil), do: {:ok, nil}

  defp effect_profile(user, team, profile) when is_binary(profile) do
    if team && Identity.may_use?(user, profile, team),
      do: {:ok, profile},
      else:
        {:error,
         Error.new(:not_found, %{
           profile: profile,
           reason:
             "you start no sessions on #{profile} through #{(team && team.name) || "a team"}"
         })}
  end

  defp effect_profile(_user, _team, _profile),
    do: invalid("profile names a profile", field: "profile")

  # A person's own memory is a person's: a service principal has no row to keep it under.
  defp own_memory(%User{id: id}) when is_binary(id), do: :ok

  defp own_memory(_principal),
    do: {:error, Error.new(:forbidden, %{reason: "a service principal has no memory of its own"})}

  defp memory_text(params) do
    with {:ok, text} <- memory_text_or_entries(params),
         do: {:ok, Troupe.Protocol.Memory.normalise(text)}
  end

  # A save's document: `text` as written, or `entries`, written as sections in their order
  # (`Troupe.Protocol.Memory.Entries.render/1`), each heading's text as given.
  defp memory_text_or_entries(%{"entries" => entries} = params)
       when not is_map_key(params, "text") do
    case Entries.cast(entries) do
      {:ok, entries} -> memory_string(%{"text" => Entries.render(entries)}, "text")
      {:error, reason} -> invalid(reason, field: "entries")
    end
  end

  defp memory_text_or_entries(params), do: memory_string(params, "text")

  defp memory_string(params, key) do
    case Map.get(params, key) do
      text when is_binary(text) ->
        case Troupe.Protocol.Memory.check(text) do
          :ok -> {:ok, text}
          {:error, reason} -> invalid(reason, field: key)
        end

      _ ->
        {:error, Error.new(:invalid_params, %{missing: key})}
    end
  end

  # The session and the agent a daemon names for an agent's entry are kept with the version
  # as who wrote the line, the person's own word about their own machine.
  defp save_own(user, %{"append" => entry} = params) do
    own_result(Memory.append_own(user, entry, [topic: params["topic"]] ++ written_from(params)))
  end

  defp save_own(user, params) do
    with {:ok, text} <- memory_text_or_entries(params) do
      case params["version"] do
        version when is_integer(version) and version >= 0 ->
          own_result(Memory.save_own(user, text, version))

        _ ->
          invalid("version is the version the text was edited from, 0 for none", field: "version")
      end
    end
  end

  # The level a person's machine proposes for: the organisation's, or one of their teams'.
  defp proposal_level(_user, "organisation", _team), do: {:ok, "organisation", nil}

  defp proposal_level(user, "team", name) do
    teams = user |> Identity.teams_for() |> Enum.sort_by(& &1.name)

    case {teams, name} do
      {[], _name} ->
        invalid("you are in no team, so there is no team's memory to propose for")

      {[only], nil} ->
        {:ok, "team", only}

      {teams, nil} ->
        invalid(
          "you are in #{length(teams)} teams (#{Enum.map_join(teams, ", ", & &1.name)}): " <>
            "name the one the proposal is for as team",
          field: "team"
        )

      {teams, name} ->
        case Enum.find(teams, &(&1.name == name)) do
          nil -> invalid("you are not in a team called #{name}", field: "team")
          team -> {:ok, "team", team}
        end
    end
  end

  defp proposal_level(_user, scope, _team),
    do: invalid("a proposal is for team or organisation, not #{inspect(scope)}", field: "scope")

  defp written_from(params) do
    for {key, opt} <- [{"session", :session}, {"agent", :agent}],
        value = params[key],
        is_binary(value) and value != "" and byte_size(value) <= 128,
        do: {opt, value}
  end

  defp own_result({:ok, saved}), do: {:ok, saved}

  defp own_result({:error, {:conflict, current}}) do
    {:error,
     Error.new(:conflict, %{
       reason: "your memory was saved somewhere else since; version #{current} is in force now",
       version: current
     })}
  end

  defp own_result({:error, {:full, bytes}}) do
    invalid(
      "your memory is full: with this entry it would be #{bytes} bytes, past the " <>
        "#{Troupe.Protocol.Memory.max_bytes()} a document holds; make room with `troupe memory --edit`",
      full: true
    )
  end

  defp own_result({:error, :no_person}), do: own_memory(nil)
  defp own_result({:error, reason}) when is_binary(reason), do: invalid(reason)

  # One version of the person's own: the one in force for none named, `not_found` for one
  # there is not.
  defp own_version(user, nil), do: {:ok, Memory.current(user)}

  defp own_version(user, number) when is_integer(number) do
    case Memory.version(user, number) do
      nil -> {:error, Error.new(:not_found, %{version: number})}
      found -> {:ok, found}
    end
  end

  defp own_version(_user, _other), do: invalid("version is a number", field: "version")

  defp own_against(user, shown, nil),
    do: {:ok, if(shown && shown.version > 1, do: Memory.version(user, shown.version - 1))}

  defp own_against(user, _shown, number), do: own_version(user, number)

  defp rollback_to(to) when is_integer(to) and to > 0, do: {:ok, to}

  defp rollback_to(_to),
    do: invalid("to is the number of the version to roll back to", field: "to")

  defp own_rollback(user, text, to, base) when is_integer(base) and base >= 0,
    do:
      own_result(
        Memory.save_own(user, text, base, rolled_back_to: to, note: "rolled back to v#{to}")
      )

  defp own_rollback(_user, _text, _to, _base),
    do: invalid("version is the version in force, which the rollback replaces", field: "version")

  defp own_saved(user, saved) do
    %{
      "changed" => saved.changes != %{},
      "entry" => Map.get(saved, :entry),
      "topic" => Map.get(saved, :topic),
      "user" => Memory.own(user)
    }
  end

  defp required_string(params, key) do
    case Map.get(params, key) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:error, Error.new(:invalid_params, %{missing: key})}
    end
  end

  defp role_param(nil), do: {:ok, "collaborator"}
  defp role_param(role) when role in ["owner", "collaborator", "viewer"], do: {:ok, role}
  defp role_param(_role), do: invalid("role is one of #{Enum.join(ACL.roles(), ", ")}")

  # The event a trigger fired on: a small map, already filtered by whatever received it.
  defp event_param(nil), do: {:ok, %{}}

  defp event_param(%{} = event) do
    limit = Triggers.max_event_bytes()

    if byte_size(Jason.encode!(event)) <= limit,
      do: {:ok, event},
      else: {:error, Error.new(:payload_too_large, %{field: "event", limit: limit})}
  end

  defp event_param(_other), do: invalid("event is an object")

  # What the caller says it is, or what the door says on its behalf. Absent means
  # whatever the door vouches for, which for a bare credential at `/rpc` is `api`.
  defp claimed_source(nil, context), do: {:ok, vouched(context)}

  defp claimed_source(source, context) when is_binary(source) do
    if source in Run.claimable_sources() or source == vouched(context),
      do: {:ok, source},
      else: invalid("source is one of #{Enum.join(Run.claimable_sources(), ", ")}")
  end

  defp claimed_source(_other, _context), do: invalid("source is a string")

  defp vouched(%{vouched_source: source}) when is_binary(source), do: source
  defp vouched(_context), do: "api"

  # An id nobody has used, or one that is already this person's private session. A team
  # session's id is refused here rather than quietly becoming a private row, and so is
  # somebody else's: the id space is shared, and the client picks the id. A new one has
  # the shape the daemon generates, because the id is also the session's prefix in object
  # storage and must name that prefix and nothing else.
  defp registrable(session_id, user) do
    case Sessions.get(session_id) do
      nil -> shaped(session_id)
      %Session{kind: "private", owner_subject: subject} when subject == user.subject -> :ok
      %Session{} -> {:error, Error.new(:forbidden, %{session_id: session_id})}
    end
  end

  defp register_or_claim(%{"claim" => true} = params, user) do
    with {:ok, session} <- fetch_for_claim(params["session_id"], user) do
      Sessions.claim(session.id, user.subject, params["epoch"] || session.epoch, params["device"])
    end
  end

  defp register_or_claim(params, user), do: Sessions.register(user.subject, params)

  defp fetch_for_claim(session_id, _user) do
    case Sessions.get(session_id) do
      nil -> {:error, :not_found}
      %Session{} = session -> {:ok, session}
    end
  end

  # An erased session, or one whose erasure is pending, is signed for, keyed and listed no
  # more: a daemon still running it would otherwise seal into the erased prefix and, asking
  # for an assertion, make a fresh key where the destroyed one was.
  defp own_private(session_id, user) do
    case Sessions.get(session_id) do
      %Session{kind: "private", owner_subject: subject, state: state}
      when subject == user.subject and state in ["erasure_pending", "erased"] ->
        {:error, gone(session_id)}

      %Session{kind: "private", owner_subject: subject} = session when subject == user.subject ->
        {:ok, session}

      nil ->
        {:error, Error.new(:not_found, %{session_id: session_id})}

      %Session{} ->
        {:error, Error.new(:forbidden, %{session_id: session_id})}
    end
  end

  # Not-found for anything but the caller's own erased private session, whatever it is.
  defp own_erased(session_id, user) do
    case Sessions.get(session_id) do
      %Session{kind: "private", owner_subject: subject, state: "erased"} = session
      when subject == user.subject ->
        {:ok, session}

      _other ->
        {:error, Error.new(:not_found, %{session_id: session_id})}
    end
  end

  # The owner's own, for anything; a person invited into it, for reading it and nothing
  # else: a URL to fetch a segment, a listing, never one to write.
  defp own_or_invited(session_id, user, method) do
    case own_private(session_id, user) do
      {:error, %Error{message: "forbidden"}} = refused when method in ["get", "head"] ->
        with {:error, _not_invited} <- invited_private(session_id, user), do: refused

      answer ->
        answer
    end
  end

  # A private session the caller holds an invitation into, while it is not erased. Not
  # found to anybody else, whether it exists being itself something they should not learn.
  defp invited_private(session_id, user) do
    case Sessions.get(session_id) do
      %Session{kind: "private", state: state} when state in ["erasure_pending", "erased"] ->
        {:error, gone(session_id)}

      %Session{kind: "private"} = session ->
        if Invites.invitation(session.id, user.subject),
          do: {:ok, session},
          else: {:error, Error.new(:not_found, %{session_id: session_id})}

      _other ->
        {:error, Error.new(:not_found, %{session_id: session_id})}
    end
  end

  # Who may invite into a session and take an invitation back: its owner, or an admin of a
  # pod session's team (`administered/2`). Never one being erased.
  defp inviting(session_id, user) do
    case administered(session_id, user) do
      {:ok, %Session{state: "erasure_pending"}} -> {:error, gone(session_id)}
      answer -> answer
    end
  end

  # The person an uninvite names: an invitee's subject as written, or their email.
  defp invited_subject(session, name) do
    if Invites.invitation(session.id, name) do
      name
    else
      case Invites.person(name) do
        %User{subject: subject} -> subject
        nil -> name
      end
    end
  end

  defp seen_or_invited(session_id, user) do
    with {:error, _hidden} = refused <- visible(session_id, user) do
      case invited_private(session_id || "", user) do
        {:ok, session} -> {:ok, session}
        _other -> refused
      end
    end
  end

  # A search names a session only where the caller may invite into it, and an artifact only
  # where they own it: then the people its session's profile covers are found too.
  defp searched_within(%{"artifact" => id}, user, context) when is_binary(id) do
    case Artifacts.profile_of(id, user, platform_admin?: admin?(context)) do
      {:ok, nil} -> {:ok, nil}
      {:ok, profile} -> {:ok, {:profile, profile}}
      {:error, _} = error -> error
    end
  end

  defp searched_within(params, user, _context), do: searched_session(params["session_id"], user)

  defp searched_session(nil, _user), do: {:ok, nil}
  defp searched_session(session_id, user), do: inviting(session_id, user)

  # The invitation made, once the person may be invited: a pod session's grant pushed to its
  # pod and the log's line asked of it; a private session's, the keys it carries kept.
  defp invite(session, invitee, params, user) do
    with :ok <- Invites.eligible(session, invitee),
         {:ok, invite} <-
           Invites.invite(
             session,
             invitee,
             params["role"] || "observe",
             user.subject,
             params["keys"]
           ) do
      pushed = session.kind != "private" and pushed_invite(session, invitee, invite, user)

      {:ok,
       %{
         "session_id" => session.id,
         "invite" =>
           session.id |> Invites.rows_of() |> Enum.find(&(&1["subject"] == invitee.subject)),
         "pushed" => pushed
       }}
    end
  end

  # A pod session's: the grant to its pod, and the log's line, kept as said once it is.
  defp pushed_invite(session, invitee, invite, user) do
    acl = push_acl_change(session, invitee.subject, Invites.acl_role(invite.role))
    logged = announce_invite(session, "session_invited", invitee, invite.role, user)
    if logged, do: Invites.announced(session.id, invitee.subject)
    acl and logged
  end

  # One person's role on a session, pushed to the pod holding it, as `push_acl/2` does; a
  # `nil` role is the invitation taken back, which the pod's mirror holds as refused.
  defp push_acl_change(%{worker_id: nil}, _subject, _role), do: false

  defp push_acl_change(session, subject, role) do
    change = %{"session_id" => session.id, "subject" => subject, "role" => role}

    case Fleet.get_worker(session.worker_id) do
      nil -> false
      worker -> match?({:ok, _}, Router.push(worker, "acl.changed", %{"changes" => [change]}))
    end
  end

  # The pod gives the session's log its line, `session_invited` or `session_uninvited`, as it
  # does for a share. A dormant session has no pod: an invitation's line is then written at
  # its next activation (`announce_pending/2`), and the row is the record meanwhile.
  defp announce_invite(%Session{worker_id: nil}, _type, _invitee, _role, _by), do: false

  defp announce_invite(%Session{} = session, type, invitee, role, by) do
    case Fleet.get_worker(session.worker_id) do
      nil -> false
      worker -> push_invite(worker, session, type, invitee, role, by)
    end
  end

  defp push_invite(worker, session, type, invitee, role, by) do
    invite =
      %{
        "subject" => (invitee && invitee.subject) || "",
        "display_name" => invitee && invitee.display_name,
        "role" => role,
        "by" => by.subject,
        "by_name" => Map.get(by, :display_name)
      }
      |> Map.reject(fn {_key, value} -> is_nil(value) end)

    match?(
      {:ok, _pushed},
      Router.push(worker, "invite.changed", %{
        "session_id" => session.id,
        "type" => type,
        "invite" => invite
      })
    )
  end

  # The lines a session's log did not get while no pod held it, now that one does.
  defp announce_pending(worker, session) do
    for invite <- Invites.unannounced(session.id) do
      invitee = Identity.get_user(invite.subject) || %{subject: invite.subject, display_name: nil}
      by = Identity.get_user(invite.invited_by) || %{subject: invite.invited_by}

      if push_invite(worker, session, "session_invited", invitee, invite.role, by),
        do: Invites.announced(session.id, invite.subject)
    end

    :ok
  end

  defp gone(session_id), do: Error.new(:not_found, %{session_id: session_id, reason: "erased"})

  defp invalid_row(changeset) do
    Error.new(:invalid_params, %{reason: inspect(changeset.errors)})
  end

  # A caller may narrow the listing, and may not widen it. An absent prefix is the
  # session's own; one that does not start with it is ignored rather than refused,
  # because the only thing it could be asking for is somebody else's.
  defp suffix_of(nil, prefix), do: prefix

  defp suffix_of(given, prefix) when is_binary(given) do
    if String.starts_with?(given, prefix) and not String.contains?(given, ".."),
      do: given,
      else: prefix
  end

  defp suffix_of(_given, prefix), do: prefix

  defp held(_session, nil), do: :ok
  defp held(%Session{epoch: epoch}, epoch), do: :ok
  defp held(%Session{id: id}, epoch) when is_integer(epoch), do: {:error, stale(id)}
  defp held(_session, _epoch), do: invalid("epoch is an integer")

  defp presign_method("get"), do: {:ok, :get}
  defp presign_method("put"), do: {:ok, :put}
  defp presign_method("head"), do: {:ok, :head}
  defp presign_method(_other), do: invalid("method is one of get, put, head")

  # Every key under `sessions/<id>/`, and a bounded number of them, because one request
  # that signs a thousand URLs is a request that hands out a thousand.
  defp presign_keys(params, session) do
    keys = List.wrap(params["keys"] || params["key"])
    prefix = "sessions/#{session.id}/"

    cond do
      keys == [] ->
        invalid("keys is a non-empty list of object keys")

      length(keys) > @presign_keys ->
        invalid("at most #{@presign_keys} keys in one request")

      not Enum.all?(keys, &is_binary/1) ->
        invalid("keys is a non-empty list of object keys")

      not Enum.all?(keys, &String.starts_with?(&1, prefix)) ->
        invalid("every key is under #{prefix}")

      Enum.any?(keys, &String.contains?(&1, "..")) ->
        invalid("every key is under #{prefix}")

      true ->
        {:ok, keys}
    end
  end

  defp stale(session_id) do
    Error.new(:stale_version, %{
      session_id: session_id,
      reason: "another device holds this session"
    })
  end

  # -- the create sequence ----------------------------------------------------

  # Room now: the pod has it and the client gets its endpoint, as always.
  # `active` once the pod has answered, and the endpoint handed out from that row.
  defp started({:placed, worker}, session, team, user, agent, prompt) do
    with {:ok, _pushed} <- start_on_pod(worker, session, team, agent, prompt),
         {:ok, placed} <- on_its_pod(session, worker) do
      {:ok, endpoint_for(placed, worker, user, "owner")}
    end
  end

  # No room yet, and more is coming. The session exists, the row is `pending`, and the
  # prompt is kept until there is a pod to send it to.
  defp started(:waiting, session, _team, _user, _agent, _prompt) do
    {:ok, waiting_for(Sessions.get(session.id))}
  end

  # Still waiting for a worker. The same answer `session.create` gave, so a client asking
  # again gets the same shape rather than an error it has to special-case — and gets a
  # token the moment there is somewhere to use one.
  defp minted(%Session{state: "pending"} = session, _user, _role), do: {:ok, waiting_for(session)}

  # A session that waited and was then refused its agent never ran, so there is nothing to
  # read: the client still asking after it is told why rather than handed a reader.
  defp minted(%Session{state: "read_only", failed_reason: "agent_not_here"} = session, _u, _r)
       when session.last_seq == 0,
       do: {:error, agent_refusal(session, session.agent)}

  # A link outlives the erasure of the session it was made for, and redeeming one comes
  # here without `visible/3`: no token for a session that is erased or on its way.
  defp minted(%Session{state: state} = session, _user, _role)
       when state in ["erasure_pending", "erased"],
       do: {:error, gone(session.id)}

  defp minted(%Session{} = session, user, role) do
    with {:ok, worker} <- worker_of(session) do
      {:ok, endpoint_for(session, worker, user, role)}
    end
  end

  defp retried(session) do
    case Sessions.retry(session.id) do
      {:ok, again} ->
        {:ok, again}

      {:error, :parked} ->
        {:error,
         Error.new(:conflict, %{
           reason: "this session is read-only, and nothing wakes it",
           session_id: session.id
         })}

      {:error, _erased_or_gone} ->
        {:error, gone(session.id)}
    end
  end

  # Whether a share still opens a session: not one that is gone, or erased or on its way.
  defp session_there(%Share{session_id: session_id}) do
    case Sessions.get(session_id) do
      nil ->
        {:error, Error.new(:not_found, %{reason: "that session is gone"})}

      %Session{state: state} when state in ["erasure_pending", "erased"] ->
        {:error, gone(session_id)}

      %Session{} ->
        :ok
    end
  end

  defp team_for(user, profile, wanted) do
    teams = Identity.teams_for(user)

    candidates =
      teams
      |> Enum.filter(&Identity.may_use?(user, profile, &1))
      |> then(fn list -> if wanted, do: Enum.filter(list, &(&1.name == wanted)), else: list end)

    case candidates do
      [team] ->
        {:ok, team}

      [] ->
        {:error, Error.new(:forbidden, %{reason: "no team of yours may use #{profile}"})}

      several ->
        # Several teams could pay for this. Asking is better than guessing, because the
        # answer decides whose budget and whose volume the session gets. Said in the log,
        # so an operator asked why a person could not start a session finds the line.
        Logger.info(
          "troupe plane: session.create by #{user.subject} on #{profile} asked which team: " <>
            "#{length(several)} of theirs may use it and none was named"
        )

        {:error,
         Error.new(:invalid_params, %{
           reason: "choose a team",
           teams: Enum.map(several, & &1.name)
         })}
    end
  end

  # `:unwind` says whether a failure should take the session row with it. Creating, yes:
  # a session that never started is not a session. Activating, no: the session exists
  # and its history is in object storage, and it only failed to come back right now.
  # Capacity, or a wait, or a refusal — in that order, and the middle one is the change.
  #
  # A profile that is full but may still grow makes the caller wait rather than refusing
  # them: the plane can see it needs another worker and is already asking for one, and a
  # refusal in that moment is the platform telling a person to go and find an
  # administrator about a number that is about to change by itself.
  #
  # A refusal survives exactly where a human decided it, and then it quotes them.
  defp place_or_wait(session, prompt) do
    # A profile the plane has no row for is not an error here. A pod enrols by presenting
    # a token, not by being written down, so a profile can be serving sessions before any
    # administrator has told the plane about it — and a create that refused on that would
    # refuse a session the fleet can perfectly well take. What the row decides is the
    # ceiling; no row is no ceiling.
    profile = Fleet.get_profile(session.profile)

    if profile && not Scaler.within_ceiling?(profile) do
      unwind(session)
      History.refused(profile.name)
      {:error, at_the_ceiling(profile)}
    else
      placed_or_waiting(session, prompt, profile)
    end
  end

  defp placed_or_waiting(session, prompt, profile) do
    case Placement.reserve(session.profile, session.id) do
      {:ok, %{worker: worker}} ->
        {:ok, {:placed, worker}}

      {:error, reason} when reason in [:at_capacity, :no_healthy_worker] ->
        wait_for_room(session, prompt, profile, reason)

      {:error, reason} ->
        unwind(session)
        {:error, Error.new(:unavailable, %{reason: inspect(reason)})}
    end
  end

  # Under the ceiling and no room right now, so the plane is already asking for another
  # worker and this session waits for it. Unless there is no row to ask *from*: the plane
  # cannot scale a profile it does not know about, so telling that caller to wait would be
  # telling them to wait for something nobody is going to do.
  defp wait_for_room(session, _prompt, nil, _reason) do
    unwind(session)

    {:error,
     Error.new(:unavailable, %{
       component: "profile",
       profile: session.profile,
       reason: "this plane has no record of that profile, so it cannot ask for a worker"
     })}
  end

  defp wait_for_room(session, prompt, profile, reason) do
    {:ok, _session} = Sessions.wait(session.id, prompt)
    Logger.info("troupe plane: #{session.id} waits on #{profile.name}: #{reason}")
    {:ok, :waiting}
  end

  # The one refusal that survives, and it names the person who decided it rather than
  # the machine that noticed. `at_capacity, ask your administrator to add replicas` is
  # not something anybody can act on; "this profile allows ten at once and ten are
  # running" is.
  defp at_the_ceiling(profile) do
    Error.new(:capacity, %{
      profile: profile.name,
      max_sessions: profile.max_sessions,
      reason:
        "#{profile.name} allows #{profile.max_sessions} session(s) at once, and they are running"
    })
  end

  defp unwind(session) do
    Budget.release(session.team_id, session.id, answerable_for(session), session.profile)
    Sessions.delete(session.id)
  end

  # What a client is handed when its session has no pod yet. No endpoint and no token:
  # there is nothing to connect to, and inventing one would be worse than saying so.
  #
  # The wait is bounded and the client is told by how much. Fifteen seconds is the
  # scaler's interval and a cold worker is another thirty or so on top — which is the same
  # wait the client already describes honestly when it wakes a dormant session, with the
  # same indeterminate bar and no invented percentage.
  #
  # `step` says which half of the wait it is in: `waiting_for_a_pod` until the plane has a
  # pod for it, then `pod_starting` while that pod makes the session, which on a cold pod
  # with a bundle of MCP servers is a quarter of a minute. The second is asked after
  # sooner, since it ends when the pod answers rather than when the scaler next looks.
  #
  # A third, `not_woken`, is a session its pods could not wake, waiting for its next try:
  # the reason is what failed, `activation_error` beside it, and the client asks again
  # around when the try is due.
  defp waiting_for(%Session{worker_id: nil, activation_error: %{"message" => message} = error} = session) do
    session
    |> waiting_for("not_woken", "could not wake it: #{message}", until_next_try(error))
    |> Map.put("activation_error", error)
  end

  defp waiting_for(%Session{worker_id: nil} = session) do
    waiting_for(
      session,
      "waiting_for_a_pod",
      "the profile is full and another worker is coming up",
      @wait_hint_ms
    )
  end

  defp waiting_for(%Session{} = session) do
    waiting_for(session, "pod_starting", "the pod is starting the session", @starting_hint_ms)
  end

  defp waiting_for(session, step, reason, retry_after_ms) do
    %{
      "session_id" => session.id,
      "epoch" => session.epoch,
      "state" => "pending",
      "mode" => "waiting",
      "step" => step,
      # Which profile it waits on, for a client that opened the session by id alone.
      "profile" => session.profile,
      "reason" => reason,
      "retry_after_ms" => retry_after_ms
    }
  end

  # Never sooner than a wait for a place is asked after, nor later than a minute.
  defp until_next_try(%{"next_at" => next_at}) when is_binary(next_at) do
    case DateTime.from_iso8601(next_at) do
      {:ok, at, _} -> at |> DateTime.diff(DateTime.utc_now(), :millisecond) |> max(@wait_hint_ms) |> min(60_000)
      _unreadable -> @wait_hint_ms
    end
  end

  defp until_next_try(_due_now), do: @wait_hint_ms

  defp reserve_budget(team, session) do
    slice = slice_of(session)

    case Budget.reserve(team, session.id, answerable_for(session), slice, session.profile) do
      {:ok, ceilings} ->
        {:ok, ceilings}

      {:error, {:over_budget, scope, summary}} ->
        Placement.release(session.profile, session.id)
        Sessions.delete(session.id)
        {:error, over_budget(team, scope, summary)}
    end
  end

  # Which ceiling refused, and what it has left. "Budget exhausted" without a scope is a
  # support ticket: a person at their own cap inside a team with room to spare needs to
  # be told it is *theirs*, because that is the one they can do something about.
  defp over_budget(team, scope, summary) do
    Error.new(
      :budget_exhausted,
      %{
        scope: scope,
        team: team && team.name,
        budget_micros: summary[:budget_micros],
        spent_micros: summary[:spent_micros],
        reserved_micros: summary[:reserved_micros],
        subject: summary[:subject]
      }
      |> naming_profile(scope, summary[:profile])
    )
  end

  # Whose cap a session's spend counts against. For a person, themselves. For a session
  # a trigger started, the principal's **sponsor** — the human answerable for the run —
  # which the origin already records as the subject half of the pair. A cap that counted
  # only what somebody typed into would be a cap they step around by writing a trigger.
  defp answerable_for(%{origin: %{"principal" => %{"subject" => subject}}})
       when is_binary(subject),
       do: subject

  defp answerable_for(%{owner_subject: subject}), do: subject

  # What a session reserves each time it starts: its own terms' slice, already capped by
  # what the team had when it was created, or the default.
  defp slice_of(%{terms: %{"budget_micros" => slice}}) when is_integer(slice), do: slice
  defp slice_of(_session), do: @default_slice_micros

  # The GitHub repositories the session clones, checked against the plane's App and the
  # team's own list now, before there is a row: an owner it has no installation for, a
  # repository the team does not list, or a Git host the profile does not declare, would
  # otherwise surface as a pod that could not clone. `repositories` is the list, held to
  # the profile's `spec.github` and its cap; `repository` alone is the one a session was
  # always created on, which a profile with no `spec.github` still clones; never both.
  defp repositories_for(%{"repository" => one, "repositories" => many}, _profile, _team)
       when not is_nil(one) and not is_nil(many),
       do: invalid("send repository or repositories, not both", field: "repositories")

  defp repositories_for(%{"repositories" => many}, profile, team) when not is_nil(many) do
    case GitHub.repositories(many, profile, team) do
      {:ok, held} -> {:ok, held}
      {:error, reason} -> invalid(reason, field: "repositories")
    end
  end

  defp repositories_for(params, profile, team) do
    case GitHub.repository(params["repository"], profile, team) do
      {:ok, nil} -> {:ok, []}
      {:ok, repository} -> {:ok, [Map.put(repository, "path", ".")]}
      {:error, reason} -> invalid(reason, field: "repository")
    end
  end

  # What a session's list says of who put each repository there and when.
  defp attached(entries, subject) do
    at = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    Enum.map(entries, &Map.merge(&1, %{"attached_by" => subject, "attached_at" => at}))
  end

  # Ours unless the caller brought one: the A2A facade names a session after its task.
  # One it brought has the shape ours have, or it is refused before there is a row. The
  # pod makes a directory of it, so an id that was a path would put the session's files
  # somewhere else on the pod's disk.
  defp session_id_for(nil), do: {:ok, generate_id()}

  defp session_id_for(session_id) do
    with :ok <- shaped(session_id), do: {:ok, session_id}
  end

  # A list narrowed to one session names it as ours are shaped, or is refused.
  defp listed_session(nil), do: :ok
  defp listed_session(session_id), do: shaped(session_id)

  defp shaped(session_id) do
    if SessionId.valid?(session_id),
      do: :ok,
      else: invalid("not a session id", field: "session_id")
  end

  defp create_row(session_id, user, team, profile, params, terms, origin, private_to) do
    version = bundle_version(profile)

    attrs = %{
      id: session_id,
      owner_id: user.id,
      owner_subject: user.subject,
      team_id: team.id,
      profile: profile,
      # A run that is one person's is no team's to see, whatever asked for it.
      visibility: if(private_to, do: "private", else: Map.get(params, "visibility", "private")),
      private_to: private_to,
      lifespan: params["lifespan"],
      state: "active",
      epoch: 1,
      title: params["title"],
      agent: params["agent"],
      workspace_source: params["source"],
      terms: terms,
      origin: origin,
      parent_session_id: get_in(params, ["fork", "parent"]),
      parent_seq: get_in(params, ["fork", "seq"]),
      fork_reason: get_in(params, ["fork", "reason"]),
      # Pinned at creation, to a version of one channel, and kept until its owner raises it
      # or the version is retired. A session whose agent definitions changed underneath it
      # would be a different session halfway through.
      bundle_version: version,
      bundle_channel: version && profile_channel(profile)
    }

    attrs =
      params
      |> Map.get("repositories", [])
      |> attached(user.subject)
      |> Session.holding()
      |> Map.merge(attrs)

    case Sessions.create(attrs) do
      {:ok, session} ->
        {:ok, session}

      {:error, changeset} ->
        {:error, Error.new(:invalid_params, %{reason: inspect(changeset.errors)})}
    end
  end

  # The prompt goes only here, on the first activation. A later activation replays the
  # log, in which the prompt is already the first input; sending it again would run it
  # again.
  #
  # The bundle pin comes from `bundle_params/1`, the same helper the waking path uses,
  # because a version number on its own is not a pin: a pod asks the plane for a bundle
  # by hash, or by channel *and* version, and a version with no channel matches nothing.
  # Sending only the version made every create fail the moment a channel had a bundle to
  # pin at all — which is to say, as soon as the feature was used.
  defp start_on_pod(worker, session, team, agent, prompt, opts \\ []) do
    case bundle_params(session) do
      {:ok, bundle} ->
        push_start(worker, session, team, agent, prompt, bundle, opts)

      # The rules it would start under could not be read, so no pod is asked: what is left
      # of it is what a pod's refusal leaves.
      {:error, refused} ->
        Placement.release(session.profile, session.id)
        unplaced(session, team, Keyword.get(opts, :on_failure, :delete))
        {:error, refused}
    end
  end

  defp push_start(worker, session, team, agent, prompt, bundle, opts) do
    params =
      %{
        "session_id" => session.id,
        "team" => team.name,
        "epoch" => session.epoch,
        "owner_subject" => session.owner_subject,
        "profile" => session.profile,
        "source" => session.workspace_source,
        "agent" => agent || run_as(session, team),
        "usage_seq" => session.usage_seq,
        "entitlements" => entitlement_set(session, team)
      }
      |> Map.merge(bundle)
      |> Map.merge(memory_params(session, team))
      |> Map.merge(session_terms(session))
      |> Map.merge(idle_params(team))
      |> Map.merge(fork_params(session))
      |> Map.merge(repository_params(session))
      |> Map.merge(artifact_state_params(session))
      |> then(fn params -> if prompt, do: Map.put(params, "prompt", prompt), else: params end)

    case Router.push(worker, "session.activate", params) do
      {:ok, result} ->
        activated(worker, session, params)
        {:ok, result}

      # The pod will not run the session as the agent it was given. A create answers that
      # and keeps no row; a session that waited is parked with why rather than queued again.
      {:error, %Error{data: %{"reason" => "agent_not_here"} = data}} ->
        Placement.release(session.profile, session.id)
        refused_on_pod(session, team, data["agent"], Keyword.get(opts, :on_failure, :delete))

      {:error, reason} ->
        # The pod could not take it, so nothing may be left holding a slot for it. What
        # happens to the *row* is the caller's to say: a create that never started is not
        # a session and the row goes, but a session that has been waiting is one its owner
        # has already been told about, and deleting it out from under them is worse than
        # leaving them waiting a little longer.
        Placement.release(session.profile, session.id)
        unplaced(session, team, Keyword.get(opts, :on_failure, :delete))

        {:error,
         Error.new(:unavailable, %{
           reason: "the pod did not accept the session",
           detail: inspect(reason)
         })}
    end
  end

  defp refused_on_pod(session, team, agent, :delete) do
    unplaced(session, team, :delete)

    {:error,
     Error.new(:invalid_params, %{
       field: "agent",
       agent: agent,
       reason: "#{agent} is not an agent on #{session.profile}"
     })}
  end

  defp refused_on_pod(session, _team, agent, :requeue) do
    park_refused(session)
    {:error, agent_refusal(session, agent)}
  end

  defp unplaced(session, team, :delete) do
    Budget.release(team, session.id, answerable_for(session), session.profile)
    Sessions.delete(session.id)
  end

  # Back in the queue with its prompt, and its budget still held: it is the same session,
  # it is still going to run, and the next tick of the scaler will try again. Unless it
  # was erased meanwhile, which leaves it erased.
  defp unplaced(session, _team, :requeue) do
    case Sessions.wait(session.id, session.pending_prompt) do
      {:ok, _session} -> :ok
      {:error, :erased} -> :ok
    end
  end

  # -- opening a session ------------------------------------------------------

  # Reading never activates. That is the property the whole dormancy design rests on: a
  # session that woke up because somebody looked at it would never stay dormant.
  defp read(session, user, role) do
    with {:ok, worker} <- reader_pod(session) do
      # Asked to open a reader, not told: a pod that cannot is not a failure to open,
      # because the client can still be handed the endpoint and ask again.
      Router.push(worker, "session.read", %{
        "session_id" => session.id,
        "team" => team_name(session),
        "epoch" => session.epoch,
        "owner_subject" => session.owner_subject,
        # The latest checkpoint a seal reported: the reader restores from its segment on and
        # fetches what lies before only when a read reaches there. None restores everything.
        "checkpoint_seq" => session.checkpoint_seq
      })

      {:ok, endpoint_for(session, worker, user, role, mode: "read")}
    end
  end

  # Reading a dormant session on a profile that has scaled to zero.
  #
  # A reader is not an activation: it is a short-lived process that folds a log and
  # serves it, with no actor tree and no model call, and it reserves no capacity. But it
  # does need *a pod*, and on a cold profile there is none — so the plane asks for one
  # and the caller waits, exactly as it would for a session that is waiting for room.
  #
  # The distinction is the one `PROTOCOL.md` now states outright: activation is about the
  # session, not about the pod. The session is exactly as dormant after this as before.
  defp reader_pod(session) do
    case Placement.reader(session.profile, session.worker_id) do
      {:ok, worker} ->
        {:ok, worker}

      {:error, :no_healthy_worker} ->
        warm_up(session.profile)

        {:error,
         Error.new(:unavailable, %{
           component: "worker",
           profile: session.profile,
           reason: "this profile has no worker up; one is being started",
           retry_after_ms: @wait_hint_ms
         })}

      {:error, reason} ->
        {:error, Error.new(:unavailable, %{reason: inspect(reason)})}
    end
  end

  # A profile with nothing on it has scaled to zero and will stay there: the scaler's
  # arithmetic is over sessions, and reading is not a session. So the read says it wants
  # one, which is the smallest thing that keeps "a dormant session is always readable"
  # true on a profile that costs nothing while nobody is looking.
  defp warm_up(profile_name) do
    with %{warm_workers: warm} = profile when warm == 0 <- Fleet.get_profile(profile_name),
         0 <- profile.replicas do
      {:ok, _} = Fleet.put_profile(%{name: profile_name, replicas: 1, idle_since: nil})
      Provision.sync_teams(profile_name, %{subject: "system:scaler", role: :platform_admin})
    end

    :ok
  end

  # Parked because its pod would not run it as its agent: refused before any pod is asked, as
  # any read-only session is, naming the agent that is gone and the ones it may move to.
  defp activate(%{state: "read_only", failed_reason: "agent_not_here"} = session, _user, _role) do
    agents =
      case AgentMove.offered(session) do
        {:ok, agents} -> agents
        {:error, _no_grant} -> []
      end

    {:error,
     Error.new(:forbidden, %{
       reason:
         "#{session.agent || "its agent"} is not an agent on #{session.profile} any more, so this " <>
           "session is read-only; its owner can move it to one #{session.profile} offers",
       failed_reason: "agent_not_here",
       agent: session.agent,
       agents: agents,
       session_id: session.id
     })}
  end

  # Parked after its pods could not wake it, for a cause another try cannot change: said
  # with what failed, as it was said when it was parked.
  defp activate(%{state: "read_only", activation_error: %{"message" => _}} = session, _user, _role),
    do: {:error, parked_unwoken(session)}

  defp activate(%{state: "read_only"} = session, _user, _role) do
    {:error,
     Error.new(:forbidden, %{
       reason: "this session is read-only",
       session_id: session.id
     })}
  end

  # Waiting for a place, woken or created: it is coming up when there is room, and a second
  # wake is answered as the first was, never with a second row or a pod that does not
  # hold it.
  defp activate(%{state: "pending"} = session, _user, _role), do: {:ok, waiting_for(session)}

  defp activate(%{state: "active"} = session, user, role) do
    # Already running. Activation is lookup-or-start everywhere, including here.
    with {:ok, worker} <- worker_of(session) do
      {:ok, endpoint_for(session, worker, user, role, mode: "activate")}
    end
  end

  defp activate(session, user, role) do
    # The conditional epoch bump is the decision. Exactly one caller wins it, and only
    # the winner places the session and pushes it to a pod — the others are handed the
    # same tree once the pod has it, or told to wait and ask again while it is still
    # `pending`. A design where every caller placed would spend the profile's capacity on
    # one session.
    with :ok <- may_wake(session) do
      case Sessions.activate(session.id) do
        {:ok, bumped} -> start_elsewhere(bumped, user, role)
        {:error, :not_dormant} -> join_running(session.id, user, role)
        {:error, reason} -> {:error, Error.new(:not_found, %{reason: inspect(reason)})}
      end
    end
  end

  defp may_wake(session) do
    case still_granted(session) do
      {:ok, _team} ->
        :ok

      {:error, _no_grant_or_team} ->
        {:error,
         Error.new(:forbidden, %{
           reason: "this session's team may no longer use #{session.profile}",
           session_id: session.id
         })}
    end
  end

  # The grant is what lets a team's sessions run on a profile. Revoking it parks them, and
  # this asks again wherever one would start — waking it, and placing it after a wait —
  # so none starts on a grant that has gone, however its row got past the revoke: a pod's
  # report that arrived after it, a race with it, or a team removed while the session
  # waited, which leaves no team on the row at all (Decision 697).
  defp still_granted(session) do
    case team_of(session) do
      nil ->
        {:error, :no_team}

      team ->
        if Identity.granted?(team, session.profile), do: {:ok, team}, else: {:error, :no_grant}
    end
  end

  defp start_elsewhere(session, user, role) do
    case wake_on_a_pod(session) do
      {:woken, restored, worker} -> {:ok, endpoint_for(restored, worker, user, role, mode: "activate")}
      waiting_or_refused -> waiting_or_refused
    end
  end

  # A session that took the epoch, restored on a pod with room: `{:woken, row, worker}`, or
  # the answer a wake that waits or is refused gives. One owed a raise goes only to a pod on
  # the profile's current revision, and waits for one where none has room.
  defp wake_on_a_pod(session) do
    case Placement.reserve(session.profile, session.id, placing(session)) do
      {:ok, %{worker: worker}} ->
        with {:ok, placed} <- place(session, worker),
             :ok <- reserve_budget_again(placed),
             {:ok, _} <- restore_on_pod(worker, placed),
             {:ok, restored} <- on_its_pod(placed, worker) do
          {:woken, restored, worker}
        else
          {:error, {:not_woken, row}} -> not_woken_answer(row)
          {:error, _refused} = refused -> refused
        end

      {:error, reason} when reason in [:at_capacity, :no_healthy_worker] ->
        wake_waits(session, reason)

      {:error, reason} ->
        Drain.rest(session)
        {:error, Error.new(:unavailable, %{reason: inspect(reason)})}
    end
  end

  defp placing(%Session{bundle_raise_to: to}) when is_integer(to), do: [current: true]
  defp placing(%Session{}), do: []

  # No room for a wake: it waits for a place as a create does. The row is `pending`, and
  # everything its restore needs is on it already (the epoch the wake took, its terms, its
  # team and its agent), so the scaler's pass counts it, brings a pod up for a profile at
  # none, and restores it when one has room (`admit/1`). The client is answered as a
  # waiting create is. Where nobody will bring room (the plane has no record of the
  # profile, or it is at its ceiling) the session goes back to sleep at once and says why,
  # as a create in that place is refused.
  defp wake_waits(session, reason) do
    profile = Fleet.get_profile(session.profile)

    cond do
      is_nil(profile) ->
        Drain.rest(session)

        {:error,
         Error.new(:unavailable, %{
           component: "profile",
           profile: session.profile,
           reason: "this plane has no record of that profile, so it cannot ask for a worker"
         })}

      not Scaler.within_ceiling?(profile) ->
        Drain.rest(session)
        History.refused(profile.name)
        {:error, at_the_ceiling(profile)}

      true ->
        # Its slice before it waits, as a create's: admitted later, it would otherwise
        # start in a team with nothing left, and a team with nothing left is told so now.
        with :ok <- reserve_budget_again(session) do
          waits_to_wake(session, profile, reason)
        end
    end
  end

  defp waits_to_wake(session, profile, reason) do
    case Sessions.wait(session.id, nil) do
      {:ok, waiting} ->
        Logger.info("troupe plane: #{session.id} waits to wake on #{profile.name}: #{reason}")
        {:ok, waiting_for(waiting)}

      {:error, _erased_or_gone} ->
        Budget.release(session.team_id, session.id, answerable_for(session), session.profile)
        {:error, gone(session.id)}
    end
  end

  # The reservation was given back at dormancy, so waking up takes it again — the same
  # slice, because the terms were fixed at creation. A team with nothing left cannot wake
  # a session any more than it can create one; the session stays dormant and says why.
  defp reserve_budget_again(%{team_id: nil}), do: :ok

  defp reserve_budget_again(session) do
    case Budget.reserve(
           session.team_id,
           session.id,
           answerable_for(session),
           slice_of(session),
           session.profile
         ) do
      {:ok, _ceilings} ->
        :ok

      {:error, {:over_budget, scope, summary}} ->
        Placement.release(session.profile, session.id)
        Sessions.dormant(session.id)

        {:error,
         Error.new(
           :budget_exhausted,
           %{scope: scope, team: team_name(session)}
           |> Map.merge(Map.take(summary, [:budget_micros, :spent_micros, :subject]))
           |> naming_profile(scope, summary[:profile])
         )}
    end
  end

  # Somebody else won the bump. The session is coming up; wait for the pod it landed on
  # rather than starting a second activation of the same session. Once it waits, for room
  # or for its pod to restore it, the answer is the waiting one, as for anybody who asks
  # then, and the client asks again.
  defp join_running(session_id, user, role) do
    case await_placement(session_id, System.monotonic_time(:millisecond) + 15_000) do
      {:ok, session, worker} -> {:ok, endpoint_for(session, worker, user, role, mode: "activate")}
      {:waiting, session} -> {:ok, waiting_for(session)}
      {:error, reason} -> {:error, Error.new(:unavailable, %{reason: inspect(reason)})}
    end
  end

  # Placed is `active` on a pod: the pod has answered. A row naming a pod and still
  # `pending` is one that pod is making, and its endpoint answers `not_found` until it has.
  defp await_placement(session_id, deadline) do
    case Sessions.get(session_id) do
      %Session{state: "pending"} = session ->
        {:waiting, session}

      %Session{state: "active", worker_id: worker_id} = session when is_binary(worker_id) ->
        case Fleet.get_worker(worker_id) do
          nil -> {:error, :pod_gone}
          worker -> {:ok, session, worker}
        end

      _not_yet ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:error, :activation_timed_out}
        else
          Process.sleep(25)
          await_placement(session_id, deadline)
        end
    end
  end

  defp place(session, worker) do
    case Sessions.place(session.id, worker) do
      {:ok, placed} -> {:ok, placed}
      {:error, reason} -> {:error, Error.new(:internal_error, %{reason: inspect(reason)})}
    end
  end

  # Terms and origin travel on every activation, because the pod applies the terms to
  # the tree it is about to start and records the origin in `session_created` only the
  # first time. The prompt does not: see `start_on_pod/5`.
  #
  # `on_failure: :requeue` is a woken session that waited: a pod that does not take it
  # leaves it waiting for the next pass, its slot given back, as a create that waited is
  # left, since its owner has been told it is coming.
  # A session that never ran and still holds the prompt it waited with (parked for its agent
  # and moved, then woken) has an empty log: the pod starts it as a create would, with the
  # prompt and where its workspace comes from. One that ran holds none, and the pod
  # replays its log.
  defp first_start_params(%Session{pending_prompt: prompt} = session) when is_binary(prompt) do
    %{"prompt" => prompt, "source" => session.workspace_source}
    |> Map.merge(fork_params(session))
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp first_start_params(%Session{}), do: %{}

  defp restore_on_pod(worker, session, opts \\ []) do
    case bundle_params(session) do
      {:ok, bundle} ->
        push_restore(worker, session, bundle, opts)

      # As for a start: no pod is asked, and the session is left as a pod's refusal leaves it.
      {:error, refused} ->
        not_restored(worker, session, Keyword.get(opts, :on_failure, :strand))
        {:error, refused}
    end
  end

  defp push_restore(worker, session, bundle, opts) do
    params =
      %{
        "session_id" => session.id,
        "epoch" => session.epoch,
        "owner_subject" => session.owner_subject,
        "profile" => session.profile,
        "team" => team_name(session),
        # Where the ledger got to in this session's log. The pod folds forward from here
        # and reports what is missing, which is how a session that ran while the plane
        # was unreachable still gets charged.
        "usage_seq" => session.usage_seq,
        # The agent it runs as, which its root comes back on unless its log says it was
        # switched since: without it the pod would take its own default.
        "agent" => run_as(session, team_of(session)),
        # Re-resolved at every activation rather than read back from the log, from the
        # version the session runs on, not the channel's current one: a grant changed
        # since narrows it at the next wake, and a newer publish's entries are not in the
        # pinned version. The pod records the re-resolved set on its `config_upgraded`.
        "entitlements" => entitlement_set(session, team_of(session))
      }
      |> Map.merge(bundle)
      |> Map.merge(memory_params(session, team_of(session)))
      |> Map.merge(session_terms(session))
      |> Map.merge(idle_params(team_of(session)))
      |> Map.merge(repository_params(session))
      |> Map.merge(artifact_state_params(session))
      |> Map.merge(first_start_params(session))

    case Router.push(worker, "session.activate", params) do
      {:ok, result} ->
        activated(worker, session, params)
        :ok = Sessions.prompt_sent(session.id)
        :ok = Sessions.woke(session.id)
        {:ok, result}

      # The pod could not put the tree back and says why: the directory the session was
      # recorded in is gone, and nothing restores it. Not a blip worth another try, so the
      # session is parked read-only — history readable, nothing activates it again —
      # rather than every open meeting the same failure (Decision 661). What waking it
      # took goes back here, whether or not the pod's own report of it arrives.
      {:error, %Error{data: %{"reason" => "workspace_gone"}} = reason} ->
        Drain.park(session)

        {:error,
         Error.new(:forbidden, %{
           reason: "this session's workspace is gone; it is read-only now",
           session_id: session.id,
           detail: inspect(reason)
         })}

      # The pod will not run it as its agent: parked, as above, with why on its row.
      {:error, %Error{data: %{"reason" => "agent_not_here"} = data}} ->
        park_refused(session)
        {:error, agent_refusal(session, data["agent"])}

      # The pod answered that it could not wake it, and why: kept on the row, which waits
      # for its next try (`not_woken/2`).
      {:error, %Error{} = refused} ->
        Placement.release(session.profile, session.id)
        {:error, {:not_woken, not_woken(session, refused)}}

      # Dormant again, holding neither the slot nor the slice it was just given: the pod
      # that refused it will not report a dormancy that would give them back.
      {:error, reason} ->
        not_restored(worker, session, Keyword.get(opts, :on_failure, :strand))

        {:error,
         Error.new(:unavailable, %{
           reason: "the pod did not accept the session",
           detail: inspect(reason)
         })}
    end
  end

  # A class of failure that another try cannot change: an archive the restore refuses, an
  # object that will not decrypt under the session's key.
  @unchanging ["restore_refused", "decrypt_failed"]
  @tries_before_parking 3

  # A session a pod could not wake. Its row keeps the failure, counts it and says when the
  # next try is due, doubling the wait each time (`Sessions.activation_failed/4`); it waits,
  # holding its slice, and the scaler's pass tries it again once that time has come, whoever
  # is looking. One whose failure cannot change is parked read-only after three tries, as
  # one whose workspace is gone is parked at once, the failure kept on its row. Answers the
  # row as it is now.
  defp not_woken(session, %Error{data: data} = refused) do
    data = if is_map(data), do: data, else: %{}
    class = if is_binary(data["class"]), do: data["class"], else: "other"
    message = data["message"] || data["reason"] || refused.message

    case Sessions.activation_failed(session.id, class, to_string(message)) do
      {:ok, failed} -> after_failure(failed, class)
      {:error, _erased_or_gone} -> Sessions.get(session.id)
    end
  end

  defp after_failure(%Session{activation_error: %{"attempts" => tries}} = failed, class)
       when class in @unchanging and tries >= @tries_before_parking do
    Drain.park(failed)
    Logger.warning("troupe plane: #{failed.id} could not be woken (#{class}) #{tries} times; read-only")
    Sessions.get(failed.id)
  end

  defp after_failure(%Session{activation_error: error} = failed, class) do
    Logger.warning(
      "troupe plane: #{failed.id} could not be woken (#{class}, try #{error["attempts"]}); next at #{error["next_at"]}"
    )

    case Sessions.wait(failed.id, nil) do
      {:ok, waiting} -> waiting
      {:error, _erased_or_gone} -> Sessions.get(failed.id)
    end
  end

  # What the person who woke it is told: that it waits for its next try, or that it is
  # read-only now, in the words a session whose workspace is gone is parked with.
  defp not_woken_answer(%Session{state: "read_only"} = session), do: {:error, parked_unwoken(session)}
  defp not_woken_answer(%Session{state: "pending"} = session), do: {:ok, waiting_for(session)}
  defp not_woken_answer(%Session{} = session), do: {:error, gone(session.id)}
  defp not_woken_answer(nil), do: {:error, Error.new(:not_found, %{reason: "that session is gone"})}

  defp parked_unwoken(session) do
    Error.new(:forbidden, %{
      reason:
        "this session could not be woken: #{session.activation_error["message"]}; it is read-only now",
      session_id: session.id,
      activation_error: session.activation_error
    })
  end

  defp not_restored(worker, session, :strand), do: Drain.strand(worker, session.id)

  # Its slice stays reserved: it is still waiting, and a waiting session holds its money.
  defp not_restored(_worker, session, :requeue) do
    Placement.release(session.profile, session.id)

    case Sessions.wait(session.id, nil) do
      {:ok, _session} -> :ok
      {:error, _erased_or_gone} -> :ok
    end
  end

  # -- shared -----------------------------------------------------------------

  defp endpoint_for(session, worker, user, role, opts \\ []) do
    role = to_string(role)

    claims = %{
      "sub" => user.subject,
      "name" => user.display_name,
      "session_id" => session.id,
      "role" => role,
      "scopes" => Enum.map(Token.scopes_for(role), &Atom.to_string/1),
      "team" => team_name(session)
    }

    {token, expires_at} =
      case Tokens.mint(claims, audience: worker.id) do
        {:ok, jwt, payload} -> {jwt, payload["exp"]}
        {:error, _reason} -> {nil, nil}
      end

    # `state` is the session's as this answer leaves it. `active` says the endpoint runs
    # it; anything else says the pod only serves its history, so a client opens it with
    # `activate` before its first activating command rather than sending that to a pod
    # that does not hold the session (PROTOCOL.md §6, "A session that moves").
    %{
      "session_id" => session.id,
      "epoch" => session.epoch,
      "mode" => Keyword.get(opts, :mode, "activate"),
      "state" => session.state,
      "endpoint" => worker.endpoint,
      "worker_id" => worker.id,
      "pod" => worker.pod_name,
      "role" => role,
      # Whose it is, which a client opening it marks it with: the team's or its owner's.
      "visibility" => session.visibility,
      # What it works on, so a client that opens it can say so before reading its row.
      "repositories" => Enum.map(Session.repositories(session), &repository_json/1),
      # Why its pods could not wake it, where they cannot, for a client that reads it while
      # it waits for its next try or since it was parked for it; null otherwise.
      "activation_error" => session.activation_error,
      "token" => token,
      "expires_at" => expires_at
    }
  end

  # A relayed session's laptop, or when it was last there.
  defp remote_online(offer) do
    case Remote.laptop(offer.session_id) do
      nil ->
        {_state, since} = Remote.presence(offer)

        {:error,
         Error.new(:unavailable, %{
           reason: "the laptop is offline",
           offline_since: since && DateTime.to_iso8601(since)
         })}

      pid ->
        {:ok, pid}
    end
  end

  # Where a client attaches to a relayed session: under this plane's own address where
  # the deployment names it, else the path, which a client takes against the plane it
  # called.
  defp relay_endpoint do
    case Application.get_env(:troupe_plane, :base_url) do
      base when is_binary(base) and base != "" ->
        uri = URI.parse(String.trim_trailing(base, "/"))
        scheme = if uri.scheme == "https", do: "wss", else: "ws"
        URI.to_string(%{uri | scheme: scheme, path: (uri.path || "") <> "/v1/relay/session"})

      _none ->
        "/v1/relay/session"
    end
  end

  # A parent that is erased, archived or read-only is not a parent: a sibling of a
  # session nobody may write to is a session the caller could not have reached.
  # -- shares -----------------------------------------------------------------

  # A capability is minted by somebody who could have steered the session themselves. A
  # viewer minting a link would be a viewer handing out a view they were given, which is
  # the one thing an `observe` grant is supposed not to be.
  defp sharer_scope(user, session) do
    case Sessions.role_for(user, session) do
      scope when scope in [:admin, :control] ->
        {:ok, scope}

      _watching ->
        {:error,
         Error.new(:forbidden, %{
           reason: "sharing a session needs control of it, not a view of it"
         })}
    end
  end

  # Never `admin`, whatever the person minting it holds — including its owner. A capability
  # that could administer a session could mint further capabilities, and a link that mints
  # links is a link nobody can reason about: not the person who sent it, and not the person
  # auditing it later.
  #
  # The other half of "you cannot share more than you hold" is upstream: `sharer_scope/2`
  # has already refused a viewer, and the two roles left are the two a share may carry. It
  # is not restated here, because a second copy of a rule is a second place for it to drift.
  defp share_role(nil, _mine), do: {:ok, "observe"}

  defp share_role("admin", _mine) do
    {:error,
     Error.new(:forbidden, %{
       reason: "a share is observe or control; a link may not administer a session"
     })}
  end

  defp share_role(role, _mine) when role in ["observe", "control"], do: {:ok, role}

  defp share_role(_other, _mine), do: invalid("role is observe or control")

  # Bounded by the team's ACL, through the ladder rather than off the column: a platform
  # that has turned steering off has turned it off for every team, and a team that turns it
  # off stops being shareable at `control` on the next request rather than the next edit.
  defp share_within_team(%Session{team_id: nil}, _role), do: :ok
  defp share_within_team(%Session{}, "observe"), do: :ok

  defp share_within_team(%Session{} = session, "control") do
    case team_of(session) do
      nil ->
        :ok

      team ->
        if Ladder.resolve(team).members_may_control do
          :ok
        else
          {:error,
           Error.new(:forbidden, %{
             reason: "this team's members may not steer a session, so a link may not either"
           })}
        end
    end
  end

  # Required, and capped. A share with no end is an ACL entry nobody remembers granting,
  # and the cap is what stops "share this" quietly meaning "for ever".
  @share_default_seconds 7 * 24 * 60 * 60
  @share_max_seconds 30 * 24 * 60 * 60

  defp share_expiry(nil), do: share_expiry(@share_default_seconds)

  defp share_expiry(seconds) when is_integer(seconds) and seconds > 0 do
    if seconds <= @share_max_seconds do
      {:ok, DateTime.add(DateTime.utc_now(), seconds, :second)}
    else
      {:error,
       Error.new(:invalid_params, %{
         reason: "a share lasts at most #{div(@share_max_seconds, 86_400)} days",
         max_seconds: @share_max_seconds
       })}
    end
  end

  defp share_expiry(_other), do: invalid("expires_in_seconds is a number of seconds, or absent")

  defp share_of(nil, _session_id), do: {:error, Error.new(:invalid_params, %{missing: "share"})}

  defp share_of(id, session_id) do
    case Sessions.get_share(id) do
      nil -> {:error, Error.new(:not_found, %{share: id})}
      %Share{session_id: ^session_id} = share when is_binary(session_id) -> {:ok, share}
      %Share{} = share when is_nil(session_id) -> {:ok, share}
      %Share{} -> {:error, Error.new(:not_found, %{share: id})}
    end
  end

  # One sentence for each way a link can fail, because "no" on a link somebody was sent is
  # a dead end unless it says which kind of no it is: the wrong link, a link whose time is
  # up, one somebody ended, or one that was not for them.
  #
  # A session that is gone, or erased or on its way, is refused before the share is counted
  # as used and before the audit says it was redeemed.
  defp redeemed(secret, user) do
    case Sessions.redeem_share(secret, user.subject, &session_there/1) do
      {:ok, share} ->
        {:ok, share}

      {:error, %Error{} = error} ->
        {:error, error}

      {:error, :expired} ->
        {:error, Error.new(:forbidden, %{reason: "that link has expired"})}

      {:error, :revoked} ->
        {:error, Error.new(:forbidden, %{reason: "that link was revoked"})}

      {:error, :not_for_you} ->
        {:error, Error.new(:forbidden, %{reason: "that link was made out to somebody else"})}

      {:error, :no_such_share} ->
        {:error, Error.new(:not_found, %{reason: "no such link"})}
    end
  end

  # An empty string is somebody leaving a field blank, which means absent. A share with an
  # audience of "" would be a share made out to nobody and refused to everybody.
  defp presence(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp presence(_other), do: nil

  defp share_json(%Share{} = share) do
    %{
      "id" => share.id,
      "session_id" => share.session_id,
      "role" => share.role,
      "state" => Share.state(share, DateTime.utc_now()),
      "created_by" => share.created_by,
      "expires_at" => DateTime.to_iso8601(share.expires_at),
      "audience" => share.audience,
      "revoked_at" => share.revoked_at && DateTime.to_iso8601(share.revoked_at),
      "revoked_by" => share.revoked_by,
      "redeemed_count" => share.redeemed_count,
      "last_redeemed_at" => share.last_redeemed_at && DateTime.to_iso8601(share.last_redeemed_at)
    }
  end

  # The pod holding the session appends the durable event and drops the capability from its
  # mirror, so a connection already open on a revoked link stops on its next command rather
  # than at its next token. A dormant session has no pod; the row is the record until it
  # wakes, and it wakes reading it.
  defp announce_share(%Session{worker_id: nil}, _share, _type), do: false

  defp announce_share(%Session{} = session, %Share{} = share, type) do
    case Fleet.get_worker(session.worker_id) do
      nil ->
        false

      worker ->
        match?(
          {:ok, _pushed},
          Router.push(worker, "share.changed", %{
            "session_id" => session.id,
            "type" => type,
            "share" => %{
              "id" => share.id,
              "role" => share.role,
              "expires_at" => DateTime.to_iso8601(share.expires_at),
              "audience" => share.audience,
              "reason" => share.revoked_reason
            }
          })
        )
    end
  end

  defp spawnable(%Session{state: state}) when state in ["erased", "archived"] do
    {:error, Error.new(:forbidden, %{reason: "that session is #{state}"})}
  end

  defp spawnable(%Session{team_id: nil}) do
    {:error, Error.new(:forbidden, %{reason: "a private session has no team to spawn into"})}
  end

  defp spawnable(%Session{}), do: :ok

  defp forkable(%Session{state: state}, _user)
       when state in ["erasure_pending", "erased", "archived"] do
    {:error, Error.new(:forbidden, %{reason: "that session is #{state}"})}
  end

  # `:control`, not `:observe`. Somebody who may watch a session may already read every
  # word of it — but a fork makes a copy they own, under a key of their own, that survives
  # the original's erasure. That is a republication, and the person who can authorise it is
  # somebody who could have written the session in the first place.
  defp forkable(%Session{} = parent, user) do
    case Sessions.role_for(user, parent) do
      role when role in [:admin, :control] ->
        :ok

      _watching ->
        {:error,
         Error.new(:forbidden, %{
           reason: "forking a session needs control of it, not a view of it"
         })}
    end
  end

  defp fork_reason(nil), do: {:ok, "attempt"}

  defp fork_reason(reason) when is_binary(reason) do
    if Fork.reason?(reason),
      do: {:ok, reason},
      else: invalid("reason is one of #{Enum.join(Fork.reasons(), ", ")}")
  end

  defp fork_reason(_other), do: invalid("reason is a name, or absent")

  # Resolved here and written down, rather than left as "the head" for the pod to work out
  # when it gets there. "The head" stops being true the moment the parent says another
  # word, and a lineage whose point drifted between the row and the copy would be a
  # lineage nobody could check.
  #
  # The head is the parent's *last sealed* sequence, which is the whole of what a fork can
  # be made from: the copy reads segments in object storage, and a turn still in a running
  # pod's memory is not in one. So a session that has just said something is forked at its
  # last seal, and the seconds between are the seconds a fork does not include.
  defp fork_seq(nil, %Session{last_seq: head}) when is_integer(head) and head > 0,
    do: {:ok, head}

  defp fork_seq(nil, %Session{}) do
    {:error,
     Error.new(:invalid_params, %{
       reason: "that session has not sealed anything yet, so there is nothing to fork"
     })}
  end

  defp fork_seq(seq, %Session{last_seq: head}) when is_integer(seq) and seq > 0 do
    if is_integer(head) and seq <= head do
      {:ok, seq}
    else
      {:error,
       Error.new(:invalid_params, %{
         reason: "that session has only sealed through #{head || 0}",
         sealed_through: head || 0
       })}
    end
  end

  defp fork_seq(_other, _parent), do: invalid("seq is a sequence number in the parent, or absent")

  # An attempt or a branch is a team session forking within its team, which a pod can do:
  # it holds both keys. An import is a *private* session becoming a team one, and a private
  # session's key lives under a path no pod role covers — so no pod can read the parent, and
  # the copy is the client's to make from the machine that holds the key. The plane's part
  # is the same either way: the row, the lineage, and the budget.
  defp fork_shape(%Session{team_id: nil}, reason) when reason != "import" do
    {:error,
     Error.new(:forbidden, %{
       reason: "a private session forks as an import, from the device that holds its key"
     })}
  end

  defp fork_shape(%Session{team_id: team_id}, "import") when not is_nil(team_id) do
    {:error, Error.new(:invalid_params, %{reason: "an import starts from a private session"})}
  end

  defp fork_shape(%Session{}, _reason), do: :ok

  # An attempt or a branch runs what its parent ran. An import has no parent profile to
  # inherit — a private session runs on somebody's laptop and is never placed — so the
  # person bringing it in says which profile it lands on, and there is no sensible default
  # to invent for them.
  defp fork_profile(%Session{profile: nil}, wanted) when is_binary(wanted), do: {:ok, wanted}

  defp fork_profile(%Session{profile: nil}, _none) do
    invalid("an import says which profile the session lands on")
  end

  defp fork_profile(%Session{profile: profile}, _wanted), do: {:ok, profile}

  # The parent's offering, not the team's. `nil` is allowed and means the profile's
  # default agent, which the parent could certainly run.
  defp agent_within(_parent, nil), do: {:ok, nil}

  defp agent_within(%Session{} = parent, agent) when is_binary(agent) do
    offering =
      offering(parent.profile, Identity.entitlements_for(team_of(parent), parent.profile))

    %{agents: agents} = offering

    cond do
      agent in agents ->
        {:ok, agent}

      agent in Map.get(offering, :functions, []) ->
        {:error,
         Error.new(:invalid_params, %{
           reason: AgentDefinition.function_refusal(agent),
           agents: agents
         })}

      true ->
        {:error,
         Error.new(:forbidden, %{
           reason: "the parent session cannot run an agent named #{agent}",
           agents: agents
         })}
    end
  end

  defp agent_within(_parent, _other), do: invalid("agent is a name, or absent")

  # A session whose erasure is pending is looked at and erased again, and nothing else: it
  # is not read, woken, minted for, forked, spawned from or shared while its key may still
  # be there (Decisions 756 and 811). `:erasing` is what `session.get` and `session.erase`
  # pass to see it.
  defp visible(session_id, user, erasing \\ :refused)

  defp visible(nil, _user, _erasing),
    do: {:error, Error.new(:invalid_params, %{missing: "session_id"})}

  defp visible(session_id, user, erasing) do
    case Sessions.get(session_id) do
      nil ->
        {:error, Error.new(:not_found, %{session_id: session_id})}

      %{state: "erased"} ->
        {:error, gone(session_id)}

      session ->
        # Not-found rather than forbidden: whether a session exists is itself something
        # a person who cannot see it should not learn.
        cond do
          is_nil(Sessions.role_for(user, session)) ->
            {:error, Error.new(:not_found, %{session_id: session_id})}

          session.state == "erasure_pending" and erasing != :erasing ->
            {:error, gone(session_id)}

          true ->
            {:ok, session}
        end
    end
  end

  # A session the caller may administer: as its owner, or as an admin of its team. The
  # team admin's path does not go through visibility, because the sessions this exists
  # for are owned by a principal and private until somebody is let in.
  defp administered(nil, _user),
    do: {:error, Error.new(:invalid_params, %{missing: "session_id"})}

  defp administered(session_id, user) do
    case Sessions.get(session_id) do
      %{state: state} = session when state != "erased" ->
        cond do
          Sessions.role_for(user, session) == :admin ->
            {:ok, session}

          # A run that is one person's is not a team administrator's to open or share.
          is_nil(session.private_to) and administers_team?(user, session) ->
            {:ok, session}

          Sessions.role_for(user, session) ->
            {:error, Error.new(:forbidden, %{required_role: "owner"})}

          true ->
            {:error, Error.new(:not_found, %{session_id: session_id})}
        end

      _ ->
        {:error, Error.new(:not_found, %{session_id: session_id})}
    end
  end

  # Nothing shares a run that used one person's connection. The one grant there is, is
  # that person's own, which the run's principal makes as the run starts.
  defp owner_only(%Session{private_to: nil}, _subject), do: :ok
  defp owner_only(%Session{private_to: subject}, subject), do: :ok

  defp owner_only(%Session{}, _subject) do
    {:error,
     Error.new(:forbidden, %{
       reason: "this run used a personal connection and is its owner's alone"
     })}
  end

  defp inherited(context, parent),
    do: context |> Map.put(:sensitive_from, parent) |> Map.put(:private_to, parent.private_to)

  defp unshared_import(parent, "import"), do: owner_only(parent, nil)
  defp unshared_import(_parent, _reason), do: :ok

  defp administers_team?(_user, %{team_id: nil}), do: false

  defp administers_team?(user, session) do
    user |> Identity.teams_administered_by() |> Enum.any?(&(&1.id == session.team_id))
  end

  # Told to the pod holding the session, so a connection already open sees the grant
  # now. Best effort: the mirror is what the next token and `role_for/2` read, and a
  # dormant session has no pod to tell — its next activation reads the mirror.
  defp push_acl(%{worker_id: nil}, _acl), do: false

  defp push_acl(session, acl) do
    change = %{"session_id" => session.id, "subject" => acl.subject, "role" => acl.role}

    case Fleet.get_worker(session.worker_id) do
      nil -> false
      worker -> match?({:ok, _}, Router.push(worker, "acl.changed", %{"changes" => [change]}))
    end
  end

  defp reviewed(session, user) do
    case Sessions.review(session.id, user.subject) do
      {:ok, reviewed} -> {:ok, reviewed}
      {:error, reason} -> {:error, Error.new(:internal_error, %{reason: inspect(reason)})}
    end
  end

  # The repository a pod is handed on every activation, the first and each one after: the
  # pod clones on the first, and on every one it gets a new token when it next needs one
  # rather than keeping the last activation's. The repository only, never a credential:
  # that the pod asks for.
  #
  # Every repository the session holds as `repositories`, each with the directory it is
  # in, who attached it and when; `repository` beside it is the first, for a pod from
  # before the list.
  defp repository_params(%Session{} = session) do
    case Session.repositories(session) do
      [] ->
        %{}

      entries ->
        %{
          "repository" => session.repository,
          "repositories" => Enum.map(entries, &Map.delete(&1, "github"))
        }
    end
  end

  # The shared state of each artifact the session published, as the plane holds it now, for
  # the pod to lay into its workspace at this wake: what a page's readers saved is the
  # agent's to read on its next run, a trigger's included, without a call. Nothing where
  # none of its artifacts has one.
  defp artifact_state_params(%Session{} = session) do
    case ArtifactStates.of_session(session.id) do
      [] -> %{}
      states -> %{"artifact_states" => states}
    end
  end

  # A rerun's run: the lineage of its source, whose files alone the pod copies, and the
  # source's repositories where the trigger names none.
  defp rerun_params(params, nil), do: params

  defp rerun_params(params, %{session: source, seq: seq}) do
    params
    |> Map.put("fork", %{
      "parent" => source.id,
      "parent_team" => team_name(source),
      "seq" => seq,
      "reason" => "rerun"
    })
    |> with_repositories(source)
  end

  defp with_repositories(%{"repository" => named} = params, _source) when not is_nil(named),
    do: params

  defp with_repositories(%{"repositories" => named} = params, _source) when not is_nil(named),
    do: params

  defp with_repositories(params, source) do
    %{"repository" => lineage(source, :one), "repositories" => lineage(source, :several)}
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.merge(params)
  end

  # What a sibling and a fork start on: the parent's one repository as `repository`, which
  # a profile with no `spec.github` still clones, or its several as `repositories`, which a
  # create holds to the new profile's `spec.github` and cap.
  defp lineage(parent, which) do
    named = Enum.map(Session.repositories(parent), &Map.take(&1, ["owner", "name", "ref"]))

    case {named, which} do
      {[one], :one} -> one
      {[_, _ | _] = several, :several} -> several
      _none -> nil
    end
  end

  # A repository as a client reads it: where it is, who attached it, and what the session
  # did there (its branch, last commit and draft pull request).
  defp repository_json(entry) do
    %{
      "owner" => entry["owner"],
      "name" => entry["name"],
      "ref" => entry["ref"],
      "path" => entry["path"] || ".",
      "attached_by" => entry["attached_by"],
      "attached_at" => entry["attached_at"],
      "github" => blank_github(entry["github"])
    }
  end

  defp blank_github(record) when record in [nil, %{}], do: nil
  defp blank_github(record), do: record

  # The terms and origin a pod is handed on activation, from the row, and how long the
  # session lasts, which its first `session_created` records and a later change does not
  # rewrite: the log has `session_lifespan_changed` for that, and the row is the word.
  # And whether it is sensitive, so its gate holds before its log is read on the pod.
  defp session_terms(session) do
    %{
      "terms" => session.terms,
      "origin" => session.origin,
      "lifespan" => session.lifespan,
      "sensitive" => Sensitive.json(session)
    }
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.put("managed", managed_switches())
  end

  # How long the session rests with nothing to do before its pod puts it to sleep: the
  # team's idle timeout as the ladder resolves it under the platform's, the number a
  # client is told. Read at every activation, as the platform's switches are, so a team
  # that changes it reaches a session awake now at its next wake.
  defp idle_params(team) do
    case Ladder.idle_timeout_seconds(team) do
      nil -> %{}
      seconds -> %{"idle_timeout_seconds" => seconds}
    end
  end

  # The platform's two switches, re-read at every activation rather than pinned at
  # creation. A platform admin who turns one on means it for the sessions that are
  # already running, and those wake often enough that "at the next activation" is a
  # promise worth making — where "only new sessions" would leave the ones that matter
  # most running without it for as long as they stayed awake.
  defp managed_switches do
    %{
      "permission_rules_only" => Settings.get("managed_permission_rules_only") == true,
      "mcp_servers_only" => Settings.get("managed_mcp_servers_only") == true
    }
  end

  defp role_of(user, session) do
    case Sessions.role_for(user, session) do
      nil -> {:error, Error.new(:forbidden, %{session_id: session.id})}
      :admin -> {:ok, "owner"}
      :control -> {:ok, "collaborator"}
      :observe -> {:ok, "viewer"}
    end
  end

  defp must_administer(user, session) do
    if Sessions.role_for(user, session) == :admin do
      :ok
    else
      {:error, Error.new(:forbidden, %{required_role: "owner"})}
    end
  end

  defp worker_of(%{worker_id: nil} = session) do
    case Placement.reader(session.profile, nil) do
      {:ok, worker} -> {:ok, worker}
      {:error, reason} -> {:error, Error.new(:unavailable, %{reason: inspect(reason)})}
    end
  end

  defp worker_of(session) do
    case Fleet.get_worker(session.worker_id) do
      nil -> {:error, Error.new(:unavailable, %{reason: "the pod is gone"})}
      worker -> {:ok, worker}
    end
  end

  defp bundle_version(profile) do
    case profile_channel(profile) do
      nil -> nil
      channel -> Bundles.current(channel) |> then(&(&1 && &1.version))
    end
  end

  defp profile_channel(profile) when is_binary(profile) do
    case Fleet.get_profile(profile) do
      nil -> nil
      %{config_bundle_channel: channel} -> channel
    end
  end

  defp profile_channel(_none), do: nil

  # The person-mode servers a profile's current bundle carries. A profile with none is
  # every profile that existed before there was a mode.
  defp person_servers_for(user) do
    for profile <- granted_profiles(user),
        server <- Connections.person_servers(profile),
        do: {profile, server}
  end

  # The offering, the profile's agents rule and a person's listing set are
  # `Troupe.Plane.ProfileView`'s, so what `profile.get` shows and what a pod is handed
  # are one composition.
  defp offering(profile, entitlements), do: ProfileView.offering(profile, entitlements)
  defp agent_rule_of(profile), do: ProfileView.agent_rule(profile)
  defp entitlements_of(user, profile), do: ProfileView.listing_entitlements(user, profile)

  defp offering_json(profile, entitlements) do
    offering = offering(profile, entitlements)

    %{
      "channel" => offering.channel,
      "bundle_version" => offering.bundle_version,
      "bundle_hash" => offering.bundle_hash,
      "agents" => offering.agents,
      "skills" =>
        Enum.map(offering.skills, &%{"name" => &1.name, "description" => &1.description}),
      "mcp_servers" => offering.mcp_servers,
      "acp_agents" => Map.get(offering, :acp_agents, [])
    }
  end

  defp team_of(%{team_id: nil}), do: nil
  defp team_of(%{team_id: team_id}), do: Identity.fetch_team(team_id)

  # What this session may see, by name, as `session_created` and `config_upgraded`
  # record it. One team, one set: a person picks the team they create under, so a
  # session's set is that team's rather than an intersection over their teams — simpler
  # to explain and simpler to audit, and a person in two teams with different
  # entitlements can create two sessions.
  #
  # Composed from the version the activation runs the session on, the one `bundle_params/1`
  # sends beside it, and not from the channel's current one: a session pinned to a version
  # whose agent a later publish dropped still has that agent, and one a later publish
  # added is not offered to definitions that do not have it.
  defp entitlement_set(session, team) do
    session
    |> pinned_offering(Identity.entitlements_for(team, session.profile))
    |> Bundles.entitlement_set()
  end

  defp pinned_offering(session, entitlements),
    do: ProfileView.offering_at(session.profile, running_version(session), entitlements)

  @doc """
  The version `bundle_params/1` pins this activation to, by the same resolution: the
  pinned one while it is live, the current one where it was retired or its owner raised
  it, and the pinned number where nothing is published to resolve to. Public so an
  administrator's reading of what a session would load now resolves as its next wake will.
  """
  @spec running_version(Session.t()) :: integer() | nil
  def running_version(%Session{profile: profile, bundle_version: pinned} = session) do
    case Fleet.get_profile(profile) do
      %{} = row ->
        case resolve_pin(session, row) do
          {:keep, bundle} -> bundle.version
          {:upgrade, _from, bundle, _why} -> bundle.version
          {:error, _reason} -> pinned
        end

      nil ->
        pinned
    end
  end

  # Sent on every activation of a forked session, not only the first. The plane does not
  # know whether its last push landed — that is what makes retrying safe — so the pod is
  # the one that decides, by looking for segments the child already has. A child with a log
  # is a child that has already been forked.
  #
  # An import carries no instruction: its parent is a private session whose key is under a
  # path no pod role covers, so there is nothing a pod could read. The row still says what
  # it came from, and the copy is made by the device that holds the key.
  defp fork_params(%Session{parent_session_id: nil}), do: %{}
  defp fork_params(%Session{fork_reason: "import"}), do: %{}

  defp fork_params(%Session{} = session) do
    %{
      "fork" => %{
        "parent" => session.parent_session_id,
        "parent_team" => parent_team(session),
        "seq" => session.parent_seq,
        "reason" => session.fork_reason
      }
    }
  end

  # Whose key opens the parent. Usually the child's own team, and not always: a team may
  # fork a session it was given a view of, and the parent's objects are sealed to whoever
  # owned it rather than to whoever is reading it now.
  defp parent_team(%Session{parent_session_id: parent_id}) do
    case Sessions.get(parent_id) do
      nil -> nil
      parent -> team_name(parent)
    end
  end

  # The pin a start sends: the version the session is pinned to, or the channel's current
  # one when that was retired or its owner raised it, with why and who. The row's pin moves
  # only once the pod has started it there (`activated/3`, or the restart's answer): a push
  # that fails leaves the old pin, and the raise still owed.
  defp bundle_params(session) do
    case Fleet.get_profile(session.profile) do
      %{} = profile -> {:ok, session |> pin_params(profile) |> profile_params(profile)}
      nil -> unrecorded_params(session)
    end
  end

  defp pin_params(session, profile) do
    case resolve_pin(session, profile) do
      {:keep, bundle} ->
        %{
          "bundle_version" => bundle.version,
          "bundle_hash" => bundle.hash,
          "channel" => bundle.channel
        }

      {:upgrade, from, bundle, why} ->
        Map.merge(why, %{
          "bundle_version" => bundle.version,
          "bundle_hash" => bundle.hash,
          "channel" => bundle.channel,
          "bundle_upgraded_from" => from
        })

      {:error, _reason} ->
        %{"bundle_version" => session.bundle_version, "channel" => pin_channel(session, profile)}
    end
  end

  # A profile the plane has no row for was applied to the cluster directly, and its pods
  # run what its resource says: so do its sessions, the resource read at every activation
  # as a row is. The pin stays the session's version alone, as it always was for one: the
  # channel and its raises are a row's. A cluster that will not answer refuses the start:
  # the rules are a control an administrator wrote, and a session started without them
  # would be one that runs as if they had not.
  defp unrecorded_params(session) do
    pin = %{"bundle_version" => session.bundle_version}

    case Provision.unrecorded(session.profile) do
      {:ok, %{} = profile} ->
        {:ok, profile_params(pin, profile)}

      {:ok, nil} ->
        {:ok, pin}

      {:error, reason} ->
        Logger.error(
          "troupe plane: the plane has no row for #{session.profile} and could not read its " <>
            "WorkerProfile, so session #{session.id} does not start: #{inspect(reason)}"
        )

        {:error, ProfileView.rules_unavailable(session.profile, reason)}
    end
  end

  defp profile_params(pin, profile) do
    pin
    |> Map.put("repository_overrides_bundle", repository_overrides?(profile))
    |> Map.put("personal_tools", personal_tools(profile))
    |> Map.put("refuse_stale_writes", refuse_stale_writes?(profile))
    # The per-tool rules of the profile and of every profile above it, each with the one
    # that wrote it: an enforced layer for every session on its pods. Read again at every
    # activation like the two above, so a rule reaches a session at its next wake and
    # restarts no pod; an empty list takes away what was there.
    |> Map.put("permission_rules", Extends.rules(profile))
    # What makes a session sensitive and what a sensitive one is refused, the chain's in
    # effect with the profile's name, read again at every activation like the rules.
    |> put_sensitive_rules(profile)
    # Which agents exist on the profile's pods, the chain's rule composed, for the pod
    # to apply to its subagents too: the entitlement set already carries the primaries
    # it leaves. Read again at every activation like the rules; left out where the
    # profile says nothing, which the pod reads as no rule.
    |> put_agent_rule(agent_rule_of(profile))
  end

  defp put_sensitive_rules(params, %{name: name, spec: %{"sensitive" => %{} = sensitive}}) do
    rules = %{
      "markedBy" => List.wrap(sensitive["markedBy"]),
      "deny" => List.wrap(sensitive["deny"]),
      "profile" => name
    }

    Map.put(params, "sensitive_rules", rules)
  end

  defp put_sensitive_rules(params, _profile), do: params

  # The pin is a version of the session's own channel, which it was pinned on; a row from
  # before the column names none, and its profile's is the one it was read against. A raise
  # owed moves it to the profile's channel's current version, which is what was asked.
  defp resolve_pin(session, %{config_bundle_channel: target} = profile) do
    case Bundles.resolve(pin_channel(session, profile), session.bundle_version) do
      {:keep, pinned} -> raised(target, session, pinned)
      {:upgrade, from, current} -> {:upgrade, from, current, why_moved(session)}
      none -> none
    end
  end

  defp pin_channel(%Session{bundle_channel: channel}, _profile) when is_binary(channel), do: channel
  defp pin_channel(_session, %{config_bundle_channel: channel}), do: channel

  defp raised(target, %Session{bundle_raise_to: to} = session, pinned) when is_integer(to) do
    case Bundles.current(target) do
      %{version: version, channel: channel} = current
      when version > pinned.version or channel != pinned.channel ->
        {:upgrade, pinned.version, current, why_moved(session)}

      _not_newer ->
        {:keep, pinned}
    end
  end

  defp raised(_target, _session, pinned), do: {:keep, pinned}

  defp why_moved(%Session{bundle_raise_to: to, bundle_raise_by: by}) when is_integer(to) do
    %{
      "bundle_upgrade_reason" => "raised",
      "bundle_upgraded_by" => by,
      "bundle_upgraded_by_name" => by && name_of(Identity.get_user(by))
    }
  end

  defp why_moved(_session), do: %{"bundle_upgrade_reason" => "retired"}

  defp name_of(%{display_name: name}) when is_binary(name), do: name
  defp name_of(_user), do: nil

  defp put_agent_rule(params, nil), do: params

  defp put_agent_rule(params, rule),
    do: Map.put(params, "agent_rule", AgentRule.json(rule))

  # The memory documents the session reads (`Memory.for_session/2`): the organisation's, its
  # team's and its worker profile's. Read again at every activation, as the profile's
  # switches are, so a save reaches a session the next time it wakes and restarts no pod; an
  # empty list takes away what was there.
  defp memory_params(session, team),
    do: %{
      "memory" =>
        Memory.for_session(team, session.profile, Identity.get_user(session.owner_subject))
    }

  # A session the pod took holds the memory its activation carried, until its first turn
  # says what it read: kept so, it is among the readers of each document before that turn.
  # And its log is given the lines of the invitations made while no pod held it. And its pin
  # is the version the pod started it on, of the channel it was resolved on: a raise or a
  # retirement moves it here, after the pod took it, and not before the push.
  defp activated(worker, session, params) do
    :ok = Memory.activated(session, params["memory"] || [])
    :ok = announce_pending(worker, session)
    :ok = pinned_on(session, params)
  end

  defp pinned_on(session, %{"bundle_version" => version, "channel" => channel})
       when is_integer(version) do
    if version != session.bundle_version or channel != session.bundle_channel,
      do: {:ok, _pinned} = Sessions.pin_bundle(session.id, version, channel)

    :ok
  end

  defp pinned_on(_session, _params), do: :ok

  # Whether the profile lets a repository's agents and skills replace its bundle's and the
  # built-ins of the same name (Decision 826): `spec.repositoryOverridesBundle`, on only
  # when it is `true`.
  # It rides with the pin, as the entitlement set does, because the pod applies it wherever
  # it reads the bundle; and it is read again at every activation, as the channel is, so a
  # profile that turns it off reaches a session the next time it wakes.
  defp repository_overrides?(%{spec: %{"repositoryOverridesBundle" => true}}), do: true
  defp repository_overrides?(_profile), do: false

  # Whether a person may offer a session on this profile's pods their own tools (Decision
  # 862): `spec.personalTools`, `forbid` or the default `allow`. Sent beside the pin for the
  # reason the switch above is: it is the profile's word on the session, read again at every
  # activation, so a change reaches a session when it next wakes and restarts no pod.
  defp personal_tools(%{spec: %{"personalTools" => "forbid"}}), do: "forbid"
  defp personal_tools(_profile), do: "allow"

  # Whether the agent's `write_file` and `edit_file` refuse a file changed since it read it:
  # `spec.refuseStaleWrites`, on unless it is `false`. Sent beside the pin as the switch above.
  defp refuse_stale_writes?(%{spec: %{"refuseStaleWrites" => false}}), do: false
  defp refuse_stale_writes?(_profile), do: true

  defp team_name(%{team_id: nil}), do: nil

  defp team_name(session) do
    case Identity.fetch_team(session.team_id) do
      nil -> nil
      team -> team.name
    end
  end

  # A grant names a profile *and* a team, and a user in two teams that both grant `dev`
  # has one profile, not two.
  # Trimmed, at most 200 bytes, as the daemon keeps one; empty is no title.
  defp title_for(nil), do: {:ok, nil}

  defp title_for(title) when is_binary(title) do
    trimmed = String.trim(title)

    cond do
      byte_size(trimmed) > 200 -> invalid("a title is at most 200 bytes", field: "title")
      trimmed == "" -> {:ok, nil}
      true -> {:ok, trimmed}
    end
  end

  defp title_for(_other), do: invalid("a title is text", field: "title")

  # The administrator's ceiling on a profile's sessions at once, as the scaler holds a
  # create to it: none without a row, since a create is not refused there either.
  defp ceiling_of(nil), do: nil
  defp ceiling_of(row), do: Scaler.ceiling(row)

  defp granted_profiles(user) do
    user |> Identity.profiles_for() |> Enum.map(& &1.profile) |> Enum.uniq() |> Enum.sort()
  end

  defp admin?(context), do: Map.get(context, :platform_admin?, false)

  # The comments on the caller's artifacts published from a session on their own machine,
  # written since the daemon's last poll (`artifact_comments: {since}`), which the daemon
  # writes into that session's log: the plane has no way to reach a laptop's session, and
  # the daemon polls `me.memory` anyway. Beside the signed memory rather than in it: the
  # signature is the organisation's word on its memory, and the copy a machine keeps of it
  # holds no comment.
  defp with_artifact_comments(answer, user, %{"artifact_comments" => %{} = asked}),
    do: Map.put(answer, "artifact_comments", Artifacts.Comments.since(user, asked["since"]))

  defp with_artifact_comments(answer, _user, _params), do: answer

  # Who may change which memory level, as `Admin.memory_put/6` decides it: a platform admin
  # the organisation's, a team's admins that team's. A principal administers nothing.
  defp memory_roles(%{kind: "service"}, _context),
    do: %{"platform_admin" => false, "team_admin" => []}

  defp memory_roles(user, context) do
    %{
      "platform_admin" => admin?(context),
      "team_admin" => user |> Identity.teams_administered_by() |> Enum.map(& &1.name)
    }
  end

  # Resolved, not raw. What a client reads here it acts on — whether to offer a steer
  # button, when to expect a session to go dormant — and a column that the platform is
  # overriding would have the client showing an affordance the plane will refuse.
  defp team_json(team) do
    resolved = Ladder.resolve(team)

    %{
      "name" => resolved.name,
      "id" => resolved.id,
      "budget_micros" => resolved.budget_micros,
      "members_may_control" => resolved.members_may_control,
      "idle_timeout_seconds" => resolved.idle_timeout_seconds,
      # The GitHub repositories its sessions may name, `owner/name` or `owner/*`: what a
      # new session's chooser offers.
      "repositories" => get_in(team.github || %{}, ["repositories"]) || []
    }
  end

  defp blank_to_nil(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp blank_to_nil(_value), do: nil

  # `me.client_defaults`'s answer: the fields a client from before the document reads, and
  # the document, `defaults` and `enforced`, beside them.
  defp client_defaults_answer do
    provider = Settings.get("client_provider")

    models = %{
      "default" => blank_to_nil(Settings.get("client_model_default")),
      "cheap" => blank_to_nil(Settings.get("client_model_cheap")),
      "expensive" => blank_to_nil(Settings.get("client_model_expensive"))
    }

    old = %{
      "configured" => not is_nil(provider),
      "provider" => provider && to_string(provider),
      "base_url" => blank_to_nil(Settings.get("client_base_url")),
      "auth" => provider && to_string(Settings.get("client_auth")),
      "models" => models
    }

    # Where a key comes from, in the organisation's words, beside the document rather than
    # in it: a document holds only what a config file takes.
    Map.merge(old, %{
      "key_help" => blank_to_nil(Settings.get("client_key_help")),
      "defaults" => client_defaults(old, models),
      "enforced" => Settings.get("client_enforced") || %{}
    })
  end

  # `me.client_versions`'s signed body: each component's policy, and where releases are.
  defp client_versions_body do
    versions =
      Map.new(ClientVersions.components(), fn component ->
        policy = ClientVersions.policy(component)

        {component,
         %{
           "recommended" => policy.recommended,
           "minimum" => policy.minimum,
           "blocked" => policy.blocked
         }}
      end)

    %{"versions" => versions, "release" => %{"url" => ClientVersions.release_url()}}
  end

  # `initialize`'s word on chat channels: offered while the administrator has them on.
  defp chat_capabilities do
    if Notifications.chat_channels?(),
      do: %{"notification_webhooks" => true, "notification_own_webhooks" => true},
      else: %{}
  end

  defp chat("me.notifications.handle.set", params, %{user: user}),
    do: Notifications.set_handle(user, params)

  defp chat("me.notifications.test", params, %{user: user}),
    do: Notifications.test(user, params)

  defp chat("me.notifications.channel.put", params, %{user: user}),
    do: Notifications.put_channel(user, params)

  defp chat("me.notifications.channel.delete", params, %{user: user}),
    do: Notifications.delete_channel(user, params)

  defp chat("me.notifications.channel.test", params, %{user: user}),
    do: Notifications.test_channel(user, params)

  # What the two signed answers would say now, as one digest: it changes when either does.
  defp policy_revision do
    %{"versions" => client_versions_body(), "defaults" => client_defaults_answer()}
    |> Canonical.encode()
    |> Digest.sha256()
  end

  # The organisation's defaults for `me.client_defaults` (Decision 869): only what is set,
  # since a key left out is the machine's own to decide. A key an administrator chose to
  # hand to everybody (`client_key`) goes with them, below each person's own.
  defp client_defaults(old, models) do
    set = models |> Enum.reject(fn {_role, model} -> is_nil(model) end) |> Map.new()

    %{
      "provider" => old["provider"],
      "base_url" => old["provider"] && old["base_url"],
      "auth" => old["auth"],
      "api_key" => blank_to_nil(Settings.get("client_key")),
      "models" => if(set == %{}, do: nil, else: set),
      "instructions" => organisation_instructions()
    }
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  # The organisation channel's base instruction, for a signed-in laptop whose person says
  # nothing of their own. An empty one is sent: it means none.
  defp organisation_instructions do
    with channel when is_binary(channel) <- Settings.organisation_channel(),
         base when is_binary(base) <- Bundles.base_instructions(channel) do
      %{"base" => base}
    else
      _none -> nil
    end
  end

  # What `initialize` says to one client about its version: the component's policy, with
  # what it means for that version, or the refusal.
  defp client_update(nil, _version), do: {:ok, nil}

  defp client_update(component, version) do
    policy = ClientVersions.policy(component)

    case ClientUpdate.judge(policy, version) do
      {:ok, action} ->
        {:ok, ClientUpdate.client_update(component, policy, action)}

      # Signed as the policy is (#657): a client that pinned this plane's key acts on a
      # refusal only as the plane signed it, for the component and version it is.
      {:refuse, why} ->
        refusal = ClientUpdate.refusal(component, version, policy, why)
        {:error, Error.new(:update_required, Signing.signed("update_required", refusal))}
    end
  end

  defp worker_json(worker, gone) do
    %{
      "pod" => worker.pod_name,
      "ordinal" => worker.ordinal,
      "endpoint" => worker.endpoint,
      "healthy" => worker.healthy,
      "draining" => worker.draining,
      "gone" => gone,
      "capacity" => worker.capacity,
      "active_sessions" => worker.active_sessions,
      "disk_used_bytes" => worker.disk_used_bytes,
      "disk_total_bytes" => worker.disk_total_bytes,
      "version" => worker.version,
      "bundle_hash" => worker.bundle_hash
    }
  end

  # A session by its owner's name as well as their subject, where the plane knows one.
  defp session_json(session, user), do: [session] |> session_rows(user) |> hd()

  # Each with its team by name, which a client says a session is given to, and the caller's
  # role on it: a few queries for every row together, as for the owners' names.
  defp session_rows(sessions, user) do
    teams = Sessions.team_names(sessions)
    roles = Sessions.roles_for(user, sessions)
    current = current_versions(sessions)
    hours = Lifespan.hours()

    sessions
    |> Enum.map(fn session ->
      session
      |> session_row(roles[session.id])
      |> Map.put("team", teams[session.team_id])
      |> Map.put("bundle_current", current[session.profile])
      # When a throwaway session is erased if nothing keeps it, `null` for any other: what a
      # client says as "goes in 18 h". Later, never sooner, while it is awake or waits.
      |> Map.put("erases_at", Lifespan.erases_at(session, hours))
    end)
    |> Names.decorate(@owner_name)
  end

  # The version a pod session's profile's channel would start a session on now, which a
  # raise moves it to: one lookup per profile, not per row. A session on a computer has
  # no bundle, and nil.
  defp current_versions(sessions) do
    sessions
    |> Enum.reject(&(&1.kind == "private"))
    |> Enum.map(& &1.profile)
    |> Enum.uniq()
    |> Map.new(&{&1, bundle_version(&1)})
  end

  defp session_row(session, role) do
    %{
      "id" => session.id,
      "owner" => session.owner_subject,
      "profile" => session.profile,
      "kind" => session.kind,
      "device" => session.device,
      "visibility" => session.visibility,
      # How long it lasts: `throwaway`, `normal` or `persistent`.
      "lifespan" => session.lifespan,
      # One person's alone, so nothing shares it: a run that used their connection.
      "owner_only" => not is_nil(session.private_to),
      # Sensitive since when and by what (`{at, by, how}`), or `null`; never cleared.
      "sensitive" => Sensitive.json(session),
      # Which configuration this session is pinned to, a version of `bundle_channel`. It
      # does not move when a new version is published: its owner raises it to the current
      # one (`bundle_current`, beside it), or it moves when its version is retired. A
      # raise asked for that no pod has taken yet is `bundle_raise_to`.
      "bundle_version" => session.bundle_version,
      "bundle_channel" => session.bundle_channel,
      "bundle_raise_to" => session.bundle_raise_to,
      "state" => session.state,
      "epoch" => session.epoch,
      "title" => session.title,
      # The agent it was created as or last switched to; nil where the profile's default
      # ran. With when it was made, it is what "start like last time" copies.
      "agent" => session.agent,
      "created_at" => session.inserted_at && DateTime.to_iso8601(session.inserted_at),
      "last_active_at" => session.last_active_at && DateTime.to_iso8601(session.last_active_at),
      "last_seq" => session.last_seq,
      "head_hash" => session.head_hash,
      # How many keys a private session has been sealed under, and whether an invitation
      # was taken back since the last: its owner's daemon seals under the next key then.
      "key_version" => session.key_version,
      "rekey_due" => session.rekey_due,
      "object_bytes" => session.object_bytes,
      "workspace_bytes" => session.workspace_bytes,
      "pinned" => session.pinned,
      "archived" => session.archived,
      # Lifecycle the worker reported, so a queue can be rendered from this listing
      # without replaying a log. Never what the session said.
      "status" => session.status,
      "done_reason" => session.done_reason,
      "failed_reason" => session.failed_reason,
      # Why its pods could not wake it, while they cannot (`class`, `message`, `attempts`,
      # `last_at`, `next_at`), or null; kept on a session parked for it.
      "activation_error" => session.activation_error,
      # Whether the plane holds the prompt it was created with, for a first start that has
      # not happened: a session parked for its agent before it ran still does. Never the
      # prompt itself.
      "has_prompt" => is_binary(session.pending_prompt),
      "pending_approvals" => session.pending_approvals,
      "pending_questions" => session.pending_questions,
      "cost_micros" => session.cost_micros,
      "origin" => session.origin,
      # The session and archive a rerun's run started on the files of, or null.
      "rerun_of" => Session.rerun_of(session),
      # The trigger and the run that made it, where one did: what a client follows to the
      # trigger's runs and to the session the trigger came from.
      "trigger_id" => session.trigger_id,
      "run_id" => session.run_id,
      "terms" => session.terms,
      "repository" => session.repository,
      # What it did there, as its pod reported it: the branch, the last commit, the draft
      # pull request and its CI rounds. Never what the session wrote.
      "github" => session.github,
      # Every repository it holds, the one above first, each with its own record.
      "repositories" => Enum.map(Session.repositories(session), &repository_json/1),
      "reviewed_by" => session.reviewed_by,
      "reviewed_at" => session.reviewed_at && DateTime.to_iso8601(session.reviewed_at),
      "your_role" => role_name(role)
    }
  end

  defp role_name(:admin), do: "owner"
  defp role_name(:control), do: "collaborator"
  defp role_name(:observe), do: "viewer"
  defp role_name(nil), do: nil

  defp put_option(options, _key, nil), do: options
  defp put_option(options, key, value), do: Keyword.put(options, key, value)

  defp generate_id, do: SessionId.generate()
end
