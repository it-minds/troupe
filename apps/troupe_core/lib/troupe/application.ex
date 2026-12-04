defmodule Troupe.Application do
  @moduledoc """
  The core's supervision tree: sessions and the machinery they need, nothing else.

  `one_for_one`, and the ordering matters only in that the registries and the event
  bus must exist before anything that uses them.

  Notably absent is anything that renders or accepts commands. A UI is a client of the
  daemon now, in its own application, so nothing here can be made to wait on a
  terminal — which is what makes "the UI can never apply backpressure to an agent"
  structural rather than a rule someone has to remember.
  """

  use Application

  @impl Application
  def start(_type, _args) do
    children = [
      Troupe.Registry,
      Troupe.Events,
      # A person's sign-ins to their own MCP servers (Decision 741): the one process that
      # uses and refreshes them, and the sign-ins whose browser is out.
      Troupe.MCP.OAuth.Tokens,
      {DynamicSupervisor, name: Troupe.MCP.OAuth.SignIns, strategy: :one_for_one},
      # Asks the providers what they serve when a local session starts and the cached
      # list is stale (Decision 778), in the background.
      Troupe.LLM.Catalog.Refresher,
      # A repository's facts, one process each, started on first use (Decision 838).
      {DynamicSupervisor, name: Troupe.Memory.Facts.Stores, strategy: :one_for_one},
      Troupe.Sessions.Index,
      # What each session's writers last read, and the uploads answered by key, so a write
      # made on a stale read is refused and a retried one is not made twice.
      Troupe.Session.Writers,
      Troupe.Sessions
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: Troupe.Supervisor)
  end
end
