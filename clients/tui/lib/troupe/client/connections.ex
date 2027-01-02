defmodule Troupe.Client.Connections do
  @moduledoc """
  The servers on the person's profiles that act as them, as the plane lists them
  (`me.connections.list`): whether each is connected and since when, and which of their own
  triggers may use it; and removing one (`me.connections.delete`), every version of what
  they gave. `/connections` shows it. A value is never read back.

  Asked of the plane this machine is signed in to, as `/profiles` is; under Local only
  nothing is asked. A plane from before connections says so.
  """

  alias Troupe.Client.{Profiles, Remote}

  @typedoc "One server, however many profiles ask for it."
  @type row :: %{
          server: String.t(),
          slot: String.t(),
          connected: boolean(),
          since: String.t() | nil,
          host: String.t() | nil,
          profiles: [String.t()],
          triggers: [String.t()]
        }

  @doc "The rows, by server name."
  @spec list() :: {:ok, [row()]} | {:error, term()}
  def list do
    with {:ok, plane} <- Profiles.plane(nil),
         {:ok, answer} <- Remote.connections(plane) do
      {:ok, rows(answer)}
    end
  end

  @doc "Deletes what the person put in `slot`."
  @spec remove(String.t()) :: :ok | {:error, term()}
  def remove(slot) do
    with {:ok, plane} <- Profiles.plane(nil), do: Remote.remove_connection(plane, slot)
  end

  @doc "`me.connections.list`'s answer, one row a server and slot."
  @spec rows(map()) :: [row()]
  def rows(answer) do
    answer["connections"]
    |> List.wrap()
    |> Enum.group_by(&{&1["server"], &1["slot"]})
    |> Enum.map(fn {{server, slot}, [first | _] = of} ->
      %{
        server: server,
        slot: slot,
        connected: first["connected"] == true,
        since: date(first["updated_at"]),
        host: first["host"],
        profiles: of |> Enum.map(& &1["profile"]) |> Enum.uniq(),
        triggers:
          for(c <- of, t <- List.wrap(c["triggers"]), uniq: true, do: "#{t["team"]}/#{t["name"]}")
      }
    end)
    |> Enum.sort_by(&{&1.server, &1.slot})
  end

  defp date(text) when is_binary(text), do: String.slice(text, 0, 10)
  defp date(_none), do: nil

  @doc "Why the connections could not be listed or removed, in a sentence."
  @spec refusal(term()) :: String.t()
  def refusal(:unsupported), do: "this plane does not list your connections yet"
  def refusal(:local_only), do: "Local only is on: nothing is asked of a plane"
  def refusal(:logged_out), do: "not signed in to a plane: /connections lists what a plane keeps"
  def refusal(reason) when is_binary(reason), do: reason
  def refusal(reason), do: "the plane could not be asked: #{inspect(reason)}"
end
