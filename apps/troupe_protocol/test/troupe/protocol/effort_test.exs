defmodule Troupe.Protocol.EffortTest do
  use ExUnit.Case, async: true

  alias Troupe.Protocol.Effort

  test "a word is held to the lower of the two" do
    assert Effort.hold("high", "medium") == "medium"
    assert Effort.hold("low", "medium") == "low"
    assert Effort.hold("max", "xhigh") == "xhigh"
    assert Effort.hold("off", "high") == "none"
    assert Effort.lower("xhigh", "max") == "xhigh"
  end

  test "a number of tokens is held to the ceiling word's tokens" do
    assert Effort.hold("40000", "medium") == "8192"
    assert Effort.hold("2000", "medium") == "2000"
    assert Effort.hold("40000", "minimal") == "1024"
    assert Effort.higher?("40000", "8192")
    refute Effort.higher?("8192", "medium")
  end

  test "max holds nothing, a number and an unknown word included" do
    for asked <- ["max", "none", "off", "90000", "turbo"] do
      assert Effort.hold(asked, "max") == asked
      assert Effort.hold(asked, nil) == asked
    end
  end

  test "none holds everything to none" do
    for asked <- ["max", "minimal", "90000", "turbo"],
        do: assert(Effort.hold(asked, "none") == "none")
  end

  test "an unknown word becomes a lower ceiling's word" do
    assert Effort.hold("turbo", "xhigh") == "xhigh"
    assert Effort.higher?("turbo", "xhigh")
  end

  test "nothing asked stays nothing" do
    assert Effort.hold(nil, "low") == nil
    assert Effort.hold(nil, "max") == nil
    refute Effort.higher?(nil, "low")
  end

  test "the tokens a word gives are those the adapters have always sent" do
    assert Enum.map(~w(minimal low medium high xhigh max), &Effort.room/1) ==
             [1_024, 4_096, 8_192, 16_384, 32_768, 32_768]

    assert Effort.room("none") == nil
    assert Effort.room("1023") == nil
    assert Effort.room("1024") == 1_024
  end
end
