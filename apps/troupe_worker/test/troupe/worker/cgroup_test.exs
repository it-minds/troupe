defmodule Troupe.Worker.CgroupTest do
  @moduledoc """
  What a heartbeat says of the container's memory and CPU, read from a cgroup v2 directory
  laid out as the kernel lays one out, and that it says nothing where the files are not.
  """

  use ExUnit.Case, async: true

  alias Troupe.Worker.Cgroup

  @moduletag :tmp_dir

  defp cgroup!(dir, memory, usage_usec) do
    File.write!(Path.join(dir, "memory.current"), "#{memory}\n")

    File.write!(
      Path.join(dir, "cpu.stat"),
      "usage_usec #{usage_usec}\nuser_usec 1200\nsystem_usec 300\nnr_periods 0\n"
    )
  end

  test "memory is memory.current, and the CPU a rate between two readings", %{tmp_dir: dir} do
    cgroup!(dir, 734_003_200, 5_000_000)

    # The first reading has nothing to measure a rate from.
    assert {%{"memory_bytes" => 734_003_200} = first, sample} =
             Cgroup.figures(nil, dir, 1_000_000)

    refute Map.has_key?(first, "cpu_millicores")
    assert sample == {5_000_000, 1_000_000}

    # Five seconds later, two and a half seconds of CPU more: half a core.
    cgroup!(dir, 805_306_368, 7_500_000)

    assert {%{"memory_bytes" => 805_306_368, "cpu_millicores" => 500}, {7_500_000, 6_000_000}} =
             Cgroup.figures(sample, dir, 6_000_000)
  end

  test "a machine with no cgroup v2 files says nothing", %{tmp_dir: dir} do
    assert {%{} = figures, nil} = Cgroup.figures(nil, dir, 1_000_000)
    assert figures == %{}

    assert {%{}, nil} = Cgroup.figures({5_000_000, 0}, Path.join(dir, "absent"), 1_000_000)
  end

  test "a cpu.stat without usage_usec, or a counter that went back, gives no rate", %{
    tmp_dir: dir
  } do
    File.write!(Path.join(dir, "memory.current"), "1024\n")
    File.write!(Path.join(dir, "cpu.stat"), "nr_periods 0\n")
    assert {%{"memory_bytes" => 1024} = figures, nil} = Cgroup.figures({1, 0}, dir, 1_000_000)
    refute Map.has_key?(figures, "cpu_millicores")

    cgroup!(dir, 1024, 100)
    assert {figures, {100, 2_000_000}} = Cgroup.figures({5_000, 1_000_000}, dir, 2_000_000)
    refute Map.has_key?(figures, "cpu_millicores")
  end
end
