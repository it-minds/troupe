defmodule Troupe.Plane.FakeWatch do
  @moduledoc """
  An open app of a person's, as the `app` channel sees one: a process in the person's
  group that takes each delivery handed to it as a watch does
  (`Troupe.Plane.Notifications.App.take/2`, which acknowledges it) and tells the test
  `{:told, subject, method, params}`, the frame a watch would write. `silent: true` is a
  watch that never answers, as one that hung would.
  """

  alias Troupe.Plane.Notifications.App

  @doc "Open one for `subject`, linked to the caller, and wait until it is in the group."
  @spec open(String.t(), keyword()) :: pid()
  def open(subject, opts \\ []) do
    test = self()
    silent = Keyword.get(opts, :silent, false)

    pid =
      spawn_link(fn ->
        :ok = App.watching(subject)
        send(test, {:watching, subject})
        listen(test, subject, silent)
      end)

    receive do
      {:watching, ^subject} -> pid
    after
      5_000 -> raise "the fake watch for #{subject} did not join its group"
    end
  end

  defp listen(test, subject, silent) do
    receive do
      {:notification_event, event, reply} ->
        unless silent do
          {method, params} = App.take(event, reply)
          send(test, {:told, subject, method, params})
        end

        listen(test, subject, silent)
    end
  end
end
