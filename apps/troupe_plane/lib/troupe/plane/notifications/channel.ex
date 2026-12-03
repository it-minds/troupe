defmodule Troupe.Plane.Notifications.Channel do
  @moduledoc """
  A way the plane tells a person something (#1345): one implementation per kind of
  channel, reached through this behaviour by `Troupe.Plane.Notifications.Deliveries` and by
  nothing else. `Troupe.Plane.Notifications.App` (a client of the person's that is open,
  over their watch) and `Troupe.Plane.Push` (a browser of theirs with the app closed) are
  the two built-in instances, `app` and `push`; `Troupe.Plane.Notifications.Webhook`
  delivers on every webhook instance an administrator configured (#1346), each a row by
  its own name.

  ## Failure policy

  **A channel fails open.** Whatever it answers, the session or the run it tells of goes
  on as if it had been told; a channel never raises into its caller, and the plane records
  the outcome on the delivery rather than on what was told of.

  **The plane owns retries, backoff and the terminal state.** A channel makes one attempt
  per call to `deliver/3` and says how it went:

    * `:ok`: told. The delivery ends `delivered`.
    * `{:error, :retry}` or `{:error, {:retry, reason}}`: not this time, maybe the next.
      The plane tries again after a backoff, three attempts in all, and then the delivery
      ends `undelivered` with the last reason.
    * `{:error, {:retry, reason, opts}}`: the same, where `after_ms:` is how long the far
      end asked to be left (a 429's `Retry-After`), which the plane waits where it is longer
      than its backoff, and `gone: true` says that if the attempts run out on this answer
      the far end no longer exists: the delivery ends `gone` and the plane calls the
      channel's `c:gone/2`.
    * `{:error, :gone}`: the person's end of the channel no longer exists (Web Push's 404
      or 410). The delivery ends `gone` at once; the channel has already dropped whatever it
      held for that end.
    * `{:error, reason}`, anything else: a refusal no retry would change (the egress policy
      refused the host, a key cannot be read). The delivery ends `undelivered` at once, with
      the reason.

  **Lifecycle only.** The event a channel is handed is the fixed payload
  `Troupe.Plane.Notifications.Events` builds: event, session, team, state, reason, link, at.
  A channel sends no more than that, whatever its transport could carry.

  **No public contract.** An internal seam of the plane's release: it may change in any
  release, every implementation is in the tree, and a chat tool is reached through a
  webhook channel rather than code written for it.
  """

  @typedoc "The fixed payload of one event, with string keys, as `Events` builds it."
  @type event :: %{required(String.t()) => term()}

  @typedoc "How one attempt went."
  @type result ::
          :ok
          | {:error,
             :retry
             | {:retry, String.t()}
             | {:retry, String.t(), [after_ms: non_neg_integer(), gone: boolean()]}
             | :gone
             | term()}

  @doc """
  Whether the instance has anywhere to tell the person at all. A delivery is recorded only
  where it has: a plane with Web Push off, or a person with no browser subscribed, has no
  `push` delivery to record, and is not shown one that failed.
  """
  @callback reaches?(subject :: String.t()) :: boolean()

  @doc "One attempt at telling the person `subject` of `event` on `instance`."
  @callback deliver(subject :: String.t(), instance :: String.t(), event()) :: result()

  @doc """
  The far end of `instance` answered `gone: true` to every attempt of a delivery, the last
  time with `reason`: drop it, so nothing more is tried there.
  """
  @callback gone(instance :: String.t(), reason :: String.t()) :: :ok

  @optional_callbacks gone: 2
end
