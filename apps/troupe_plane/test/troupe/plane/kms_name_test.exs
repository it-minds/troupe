defmodule Troupe.Plane.KmsNameTest do
  @moduledoc """
  A person's name at the key manager, from which their policy is templated (#1611). OpenBao
  2.6 and later refuse a templated value holding `/`, `*` or `+`, so a subject with one is
  named with it written out, and every other subject is its own name, as it was.
  """

  use Troupe.Plane.DataCase, async: false

  alias Troupe.KMS.Policy
  alias Troupe.Plane.Identity
  alias Troupe.Plane.Identity.User

  defp known(subject) do
    {:ok, user} = Identity.upsert_user(%{subject: subject})
    User.kms_name(user)
  end

  test "a plus-addressed mail and a subject with a slash are named without them" do
    assert known("ada+troupe@example.test") == "ada_2Btroupe@example.test"
    assert known("tenant/ada*") == "tenant_2Fada_2A"
  end

  test "a subject OpenBao takes is its own name" do
    for subject <- [
          "bo@example.test",
          "3f2a6c1e-8b4d-4e7a-9c1b-2d5e8f0a7b6c",
          "auth0|bo_1.2"
        ] do
      assert known(subject) == subject
    end
  end

  test "the policy for such a person holds no plus sign" do
    text = Policy.person_for("secret", known("cy+1@example.test"))

    assert text =~ "troupe/people/cy_2B1@example.test/"
    refute text =~ "+"
  end

  test "two subjects written alike do not share a name" do
    assert known("di+x@example.test") == "di_2Bx@example.test"
    {:ok, other} = Identity.upsert_user(%{subject: "di_2Bx@example.test"})
    assert User.kms_name(other) == other.id
  end

  test "a name already held stays as it was" do
    {:ok, user} = Identity.upsert_user(%{subject: "ed+old@example.test"})

    user |> Ecto.Changeset.change(kms_name: "ed+old@example.test") |> Repo.update!()

    assert {:ok, again} = Identity.upsert_user(%{subject: "ed+old@example.test"})
    assert User.kms_name(again) == "ed+old@example.test"
  end
end
