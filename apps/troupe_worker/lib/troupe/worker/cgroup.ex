defmodule Troupe.Worker.Cgroup do
  @moduledoc """
  What this worker's container is using, as its own cgroup counts it: memory now, and CPU
  as a rate between two readings. What the heartbeat carries, so that the plane's record
  of a profile's pods can set a pod's memory beside the sessions on it, which is what a
  size class's requests and its sessions per pod are set from.

  cgroup v2 only, read from the container's own view of `/sys/fs/cgroup`: `memory.current`
  (bytes) and the `usage_usec` line of `cpu.stat` (microseconds of CPU used, ever). A machine
  where those files are not there, cgroup v1, or a worker run on a host's root cgroup, which
  has neither, says nothing: the heartbeat leaves the figures out rather than send a guess.
  """

  @root "/sys/fs/cgroup"

  @typedoc "A CPU reading: microseconds of CPU used, and the monotonic microsecond it was read at."
  @type sample :: {non_neg_integer(), integer()}

  @doc """
  The figures for a heartbeat, and the CPU reading to give the next call.

  `memory_bytes` when `memory.current` reads; `cpu_millicores` when `cpu.stat` reads now
  and `previous` is a reading from an earlier call: thousandths of a core used, on average,
  between the two. The first call has no rate to give.
  """
  @spec figures(sample() | nil, Path.t(), integer()) :: {map(), sample() | nil}
  def figures(previous, root \\ @root, now_us \\ System.monotonic_time(:microsecond)) do
    memory = read_integer(Path.join(root, "memory.current"))
    usage = cpu_usage(Path.join(root, "cpu.stat"))
    sample = if usage, do: {usage, now_us}

    figures =
      %{}
      |> put("memory_bytes", memory)
      |> put("cpu_millicores", rate(previous, sample))

    {figures, sample}
  end

  defp put(map, _key, nil), do: map
  defp put(map, key, value), do: Map.put(map, key, value)

  defp rate({used_before, at_before}, {used_now, at_now})
       when at_now > at_before and used_now >= used_before,
       do: div((used_now - used_before) * 1_000, at_now - at_before)

  defp rate(_previous, _now), do: nil

  defp read_integer(path) do
    with {:ok, text} <- File.read(path),
         {n, _rest} when n >= 0 <- Integer.parse(String.trim(text)) do
      n
    else
      _ -> nil
    end
  end

  defp cpu_usage(path) do
    with {:ok, text} <- File.read(path),
         "usage_usec " <> value <-
           Enum.find(String.split(text, "\n"), "", &String.starts_with?(&1, "usage_usec ")),
         {n, _rest} when n >= 0 <- Integer.parse(String.trim(value)) do
      n
    else
      _ -> nil
    end
  end
end
