defmodule Troupe.ToolRefusalsTest do
  use ExUnit.Case, async: true

  alias Troupe.Tool.Result

  defp refused(reason), do: Result.error("c1", "write_file", reason).meta[:fields]["refused"]

  test "every refusal says what refused it" do
    rule = %{action: :deny, text: "write_file", layer: :project, source: "config.yaml"}

    assert refused({:denied_by_policy, "write_file"}) == "policy"
    assert refused({:not_allowed, "write_file"}) == "policy"
    assert refused({:not_in_agent, "reader", "write_file"}) == "policy"
    assert refused({:denied_by_rule, "write_file", rule}) == "rule"
    assert refused({:denied, "write_file"}) == "person"
    assert refused({:denied, "write_file", "not now"}) == "person"
    assert refused({:denied_unattended, "write_file"}) == "unattended"
    assert refused({:denied_delegation, "reader", nil}) == "person"
    assert refused({:enoent, "x"}) == nil
    assert refused("it broke") == nil
  end

  test "a delegation's no reads as it did" do
    assert Result.error("c1", "delegate", {:denied_delegation, "reader", nil}).content ==
             "The person denied this delegation to reader."

    assert Result.error("c1", "delegate", {:denied_delegation, "reader", "later"}).content ==
             "The person denied this delegation to reader and said: later"
  end
end
