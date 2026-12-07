defmodule Troupe.Worker.UnrestorableTest do
  @moduledoc "A tree that cannot be put back is said once, in words the plane parks a session on (Decision 661)."

  use ExUnit.Case, async: true

  alias Troupe.Protocol.Error
  alias Troupe.Worker.Plane.Commands
  alias Troupe.Worker.Session.{Manager, Workspace}

  test "a gone workspace answers the plane's push as not_found/workspace_gone; anything else stays opaque" do
    assert %Error{message: "not_found", data: %{reason: "workspace_gone", detail: "/erased/ws"}} =
             Commands.activation_error({:not_a_directory, "/erased/ws"})

    assert %Error{message: "internal_error"} = Commands.activation_error({:unreadable_segment, "k", :enoent})
  end

  # An agent the profile does not have is said in words the plane parks the session on, and
  # names the agent, rather than an opaque failure the plane would try again (#882).
  test "an agent the profile does not have answers the plane as invalid_params/agent_not_here" do
    for reason <- [{:not_on_profile, "build"}, {:unknown_agent, "build"}] do
      assert %Error{message: "invalid_params", data: %{reason: "agent_not_here", agent: "build"} = data} =
               Commands.activation_error(reason)

      assert data.detail =~ "build"
    end
  end

  # A profile whose config does not load: what the plane and the person see is what to fix,
  # not `%Troupe.Config.Error{issues: [...]}`.
  test "a config that does not load is its message" do
    issue = %Troupe.Config.Issue{level: :error, source: "TROUPE_MAX_TURNS", message: "must be a whole number"}
    error = %Troupe.Config.Error{issues: [issue]}

    assert %Error{message: "internal_error", data: %{reason: reason}} = Commands.activation_error(error)
    assert reason == "the configuration did not load: TROUPE_MAX_TURNS: must be a whole number"
  end

  test "the manager reports a gone workspace to the plane, and nothing else" do
    assert %{
             "type" => "session.unrestorable",
             "session_id" => "s-1",
             "reason" => "workspace_gone",
             "detail" => "/erased/ws"
           } = Manager.unrestorable_report("s-1", {:not_a_directory, "/erased/ws"})

    assert Manager.unrestorable_report("s-1", {:stale_epoch, 2, 1}) == nil
    assert Manager.unrestorable_report("s-1", :timeout) == nil
  end

  # Each failure an activation meets answers the plane with its class and a sentence, which
  # the plane keeps on the session's row, backs off by, and parks the session on where the
  # class cannot change (#1459).
  describe "the class of a failed activation" do
    test "an archive the restore refuses is restore_refused, with what refused it" do
      root = Path.join(System.tmp_dir!(), "troupe-refused-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf!(root) end)

      {:ok, tar} = tar_of([{~c"../outside", "escaped"}])
      assert {:error, reason} = Workspace.restore(:ezstd.compress(tar), root)

      assert %Error{data: %{class: "restore_refused", message: message}} =
               Commands.activation_error(reason)

      assert message =~ "its workspace archive could not be unpacked"
      assert message =~ "outside"
    end

    test "a segment or an archive that will not decrypt is decrypt_failed" do
      for reason <- [{:unreadable_segment, "k", :invalid}, {:unreadable_segment, "k", :unknown_format}, :invalid] do
        assert %Error{data: %{class: "decrypt_failed", message: message}} = Commands.activation_error(reason)
        assert message =~ "would not decrypt"
      end
    end

    test "an object storage does not have is object_missing" do
      for reason <- [{:unreadable_segment, "k", :not_found}, :not_found] do
        assert %Error{data: %{class: "object_missing", message: message}} = Commands.activation_error(reason)
        assert message =~ "missing from storage"
      end
    end

    test "a workspace the pod cannot write is workspace_unwritable, and so is a gone directory" do
      denied = %File.Error{reason: :eacces, action: "make directory (with -p)", path: "/ws/s-1"}

      for reason <- [denied, {:activation_failed, {{denied, []}, {GenServer, :call, []}}}, {~c"a/b", :enospc}] do
        assert %Error{data: %{class: "workspace_unwritable", message: message}} = Commands.activation_error(reason)
        assert message =~ "the pod could not write"
      end

      assert %Error{data: %{reason: "workspace_gone", class: "workspace_unwritable"}} =
               Commands.activation_error({:not_a_directory, "/erased/ws"})
    end

    test "anything else is other, with what it was" do
      for reason <- [{:unreadable_segment, "k", :enoent}, {:stale_epoch, 3, 2}, :timeout] do
        assert %Error{data: %{class: "other", message: message}} = Commands.activation_error(reason)
        assert message =~ "the pod could not start it"
      end

      issue = %Troupe.Config.Issue{level: :error, source: "TROUPE_MAX_TURNS", message: "must be a whole number"}

      assert %Error{data: %{class: "other", message: "the configuration did not load: " <> _}} =
               Commands.activation_error(%Troupe.Config.Error{issues: [issue]})
    end
  end

  defp tar_of(entries) do
    path = Path.join(System.tmp_dir!(), "troupe-tar-#{System.unique_integer([:positive])}.tar")
    on_exit(fn -> File.rm(path) end)

    :ok = :erl_tar.create(String.to_charlist(path), entries)
    File.read(path)
  end
end
