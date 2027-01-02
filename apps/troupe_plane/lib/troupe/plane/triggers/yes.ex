defmodule Troupe.Plane.Triggers.Yes do
  @moduledoc """
  The owner's yes to the connections of a trigger: who said it, when, for which document
  and for which slot and host of each server.

  It is tied to the hash of the trigger's document, which is its revision's hash, so a
  change made by anybody else has a hash nobody said yes to and lends nothing until the
  owner says yes again. Nothing has to clear it: an old hash simply stops matching. It is
  also tied to the slot and host each server had when it was said, so a bundle that points
  a name somewhere else lends nothing either.
  """

  alias Troupe.Plane.Connections
  alias Troupe.Plane.Triggers.{Revision, Trigger}

  @type t :: %{String.t() => term()}

  @doc "A yes by `by` to `servers` as they are, for the document `trigger` is now."
  @spec new(Trigger.t(), String.t(), [Connections.server()], DateTime.t()) :: t()
  def new(%Trigger{} = trigger, by, servers, at \\ DateTime.utc_now()) do
    %{
      "by" => by,
      "at" => DateTime.to_iso8601(at),
      "hash" => Revision.hash(trigger),
      "servers" =>
        for(s <- servers, do: %{"server" => s.name, "slot" => s.slot, "host" => s.host})
    }
  end

  @doc "Whether the yes on `trigger` was said to the document it is now."
  @spec in_force?(Trigger.t()) :: boolean()
  def in_force?(%Trigger{connections_yes: %{"hash" => hash}} = trigger),
    do: hash == Revision.hash(trigger)

  def in_force?(%Trigger{}), do: false

  @doc "The same yes, said to the document `trigger` is now: an owner's own edit carries it."
  @spec carried(t(), Trigger.t()) :: t()
  def carried(yes, %Trigger{} = trigger), do: Map.put(yes, "hash", Revision.hash(trigger))

  @doc "Whether the yes covers `server` at the slot and host it has now."
  @spec covers?(t() | nil, Connections.server()) :: boolean()
  def covers?(%{"servers" => servers}, %{name: name, slot: slot, host: host}),
    do: Enum.any?(servers, &(&1 == %{"server" => name, "slot" => slot, "host" => host}))

  def covers?(_yes, _server), do: false

  @doc """
  The connections a trigger names, as its owner is shown them: each with the host it goes
  to now, whether a yes is in force for it, and who said yes and when.
  """
  @spec listed(Trigger.t()) :: [map()]
  def listed(%Trigger{connections: []}), do: []

  def listed(%Trigger{} = trigger) do
    now = Map.new(Connections.person_servers(trigger.profile), &{&1.name, &1})
    yes = if in_force?(trigger), do: trigger.connections_yes

    Enum.map(trigger.connections, fn name ->
      server = now[name]
      approved = server != nil and covers?(yes, server)

      %{
        "server" => name,
        "host" => server && server.host,
        "approved" => approved,
        "by" => if(approved, do: yes["by"]),
        "at" => if(approved, do: yes["at"])
      }
    end)
  end
end
