defmodule Troupe.ScratchBroughtBackTest do
  @moduledoc """
  A scratchpad document comes back after its file went (issue #1543): a pod's dormancy
  erases the directory beside the log, and a wake or a read from storage brings back the
  log alone. The log holds every `show`'s content and every `patch`'s change, so listing
  the documents writes each one again, held to the hash its last `scratch_updated` carries;
  one whose words the log does not hold is listed as lost, and refused as lost.
  """

  use Troupe.SessionCase, async: true

  alias Troupe.LLM.Fake
  alias Troupe.Scratch
  alias Troupe.Tools.{Patch, ReadFile, Show}

  @plan Enum.map_join(1..12, "", &"#{&1}. Step #{&1} of the migration.\n")

  describe "a document whose file went" do
    test "is written again as its last version, and fs.read, patch and the list agree",
         context do
      %{session: session} =
        start(context,
          steps: [
            show("plan.md", "Migration plan", @plan),
            patch("plan.md", "3. Step 3 of", "3. Step 3, in batches, of"),
            patch("plan.md", nil, "13. Count the rows."),
            {:text, "plan.md is revised."}
          ]
        )

      turn(session, "write the plan, then revise it")
      last = @plan |> String.replace("3. Step 3 of", "3. Step 3, in batches, of")
      last = last <> "13. Count the rows."

      # What a pod's dormancy does to the directory beside the log.
      File.rm_rf!(Scratch.dir(session.id))

      assert [%{name: "plan.md", version: 3, hash: hash} = document] = Scratch.list(session.id)
      refute Map.has_key?(document, :lost)
      refute Map.has_key?(Scratch.to_json(document), "lost")
      assert hash == Scratch.hash(last)
      assert File.read!(Path.join(Scratch.dir(session.id), "plan.md")) == last

      # read_file, as the agent reads it back.
      File.rm_rf!(Scratch.dir(session.id))
      assert {:ok, read} = ReadFile.run(%{"path" => "scratch:/plan.md"}, ctx(session))
      assert read =~ "13. Count the rows."

      # patch, as the agent revises it after a wake.
      File.rm_rf!(Scratch.dir(session.id))

      assert {:ok, said} =
               Patch.run(%{"name" => "plan.md", "new_string" => "14. Done."}, ctx(session))

      assert said =~ "version 4"
      assert [%{version: 4, hash: hash}] = Scratch.list(session.id)
      assert hash == Scratch.hash(last <> "\n14. Done.")
    end

    test "is listed as lost where the log does not hold its words, and refused as lost",
         context do
      %{session: session} = start(context)

      # A write the log has no call for: what a log that does not hold the call as it was
      # made leaves of a document.
      assert {:ok, _} =
               Scratch.write(ctx(session), %{
                 name: "plan.md",
                 kind: "markdown",
                 title: "Plan",
                 content: @plan
               })

      File.rm_rf!(Scratch.dir(session.id))

      assert [%{name: "plan.md", lost: true} = document] = Scratch.list(session.id)
      assert Scratch.to_json(document)["lost"] == true

      lost = "plan.md was lost while the session slept"

      assert {:error, why} = ReadFile.run(%{"path" => "scratch:/plan.md"}, ctx(session))
      assert why =~ lost
      assert why =~ "Show it again under its name with show"

      assert {:error, why} =
               Patch.run(%{"name" => "plan.md", "new_string" => "more"}, ctx(session))

      assert why =~ lost

      # Shown again, it is the next version of the name, and found again.
      assert {:ok, said} =
               Show.run(
                 %{"name" => "plan.md", "title" => "Plan", "content" => "again"},
                 ctx(session)
               )

      assert said =~ "version 2"
      assert [%{name: "plan.md", version: 2} = document] = Scratch.list(session.id)
      refute Map.has_key?(document, :lost)
    end

    test "is lost from the version whose words do not hash as logged, until shown again",
         context do
      %{session: session, fake: fake} =
        start(context,
          steps: [
            show("plan.md", "Plan", @plan),
            {:text, "shown"}
          ]
        )

      turn(session, "write the plan")

      # A version written with no call in the log, then a patch the agent makes, which the
      # log does hold: the patch has nothing to be made to, so the document cannot be had
      # again.
      assert {:ok, _} =
               Scratch.write(ctx(session), %{
                 name: "plan.md",
                 kind: "markdown",
                 title: "Plan",
                 content: "elsewhere"
               })

      Fake.push(fake, [patch("plan.md", nil, "more"), {:text, "patched"}])
      turn(session, "add to it")

      File.rm_rf!(Scratch.dir(session.id))
      assert [%{name: "plan.md", version: 3, lost: true}] = Scratch.list(session.id)
    end
  end

  # -- helpers ----------------------------------------------------------------

  defp show(name, title, content),
    do: {:tools, [{"show", %{"name" => name, "title" => title, "content" => content}}]}

  defp patch(name, old, new) do
    args = %{"name" => name, "new_string" => new}
    {:tools, [{"patch", if(old, do: Map.put(args, "old_string", old), else: args)}]}
  end

  defp start(context, opts \\ []) do
    %{session: session} = started = start_session(context, opts)
    Troupe.subscribe(session.id)
    started
  end

  defp turn(session, text) do
    Troupe.send_input(session.id, text)
    await_event(session.id, :turn_ended, 10_000)
  end

  # A call made straight to the tool, as the agent makes one.
  defp ctx(session) do
    %Troupe.Tool.Ctx{
      session_id: session.id,
      agent_path: ["root"],
      workspace: session.workspace,
      call_id: "call-#{System.unique_integer([:positive])}",
      agent_pid: self(),
      config: %Troupe.Config{}
    }
  end
end
