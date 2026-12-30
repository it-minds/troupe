defmodule Troupe.CommandsTest do
  @moduledoc """
  The command table (Decision 698) is what every client's palette is drawn from, so it
  has to be complete and unambiguous: every entry carries the fields the protocol
  promises, no name or alias is claimed twice, the sections come in their order, and an
  agent's entry is described by its definition. A command a markdown file defines
  (Decision 763) is a row of its own kind, and what it sends is its file's prompt.
  """

  use ExUnit.Case, async: true

  alias Troupe.Agent.Definition
  alias Troupe.Commands

  @fields ~w(name aliases section summary usage args availability source detail example)

  test "every built-in carries every field, and no name or alias is claimed twice" do
    entries = Commands.builtins()
    assert length(entries) > 20

    for entry <- entries do
      assert Enum.sort(Map.keys(entry) -- ~w(summaries details usages examples availabilities)) ==
               Enum.sort(@fields),
             entry["name"]

      assert entry["summary"] != "", entry["name"]
      assert String.starts_with?(entry["usage"], "/" <> entry["name"]), entry["name"]
      assert entry["section"] in Commands.sections(), entry["name"]
      assert entry["availability"] in ~w(always window local plane tui), entry["name"]

      for map <- ~w(summaries details), words = entry[map], words != nil do
        assert Map.keys(words) -- ~w(tui desktop) == [], entry["name"]
        assert Enum.all?(Map.values(words), &(is_binary(&1) and &1 != "")), entry["name"]
      end

      # A client's own usage is the same command's, and its example one of its own or none.
      for {client, usage} <- entry["usages"] || %{} do
        assert client in ~w(tui desktop), entry["name"]
        assert String.starts_with?(usage, "/" <> entry["name"]), entry["name"]
      end

      for {client, example} <- entry["examples"] || %{} do
        assert client in ~w(tui desktop), entry["name"]
        assert is_nil(example) or String.starts_with?(example, "/" <> entry["name"]), entry["name"]
      end

      # A client's own requirement is one the others could have, never a second `tui`.
      for {client, needs} <- entry["availabilities"] || %{} do
        assert client in ~w(tui desktop), entry["name"]
        assert needs in ~w(always window local plane), entry["name"]
      end

      assert entry["source"] == "builtin", entry["name"]

      for arg <- entry["args"] do
        assert Enum.sort(Map.keys(arg)) == ~w(kind name required), entry["name"]
      end
    end

    names = Enum.flat_map(entries, &[&1["name"] | &1["aliases"]])
    assert names == Enum.uniq(names)
  end

  test "the goal and the loop are entries, and help is one that opens the list" do
    names = Enum.map(Commands.builtins(), & &1["name"])
    assert "goal" in names
    assert "loop" in names
    assert "help" in names
    assert "settings" in names
  end

  test "the effort and the temperature are session entries with their usage" do
    by_name = Map.new(Commands.builtins(), &{&1["name"], &1})

    assert %{"section" => "session", "usage" => "/effort [none|minimal|low|medium|high|xhigh|max|default]"} =
             by_name["effort"]

    assert %{"section" => "session", "usage" => "/temperature [0..1|off]"} = by_name["temperature"]
  end

  # A row says what it does in words true in every client, and a client whose way of
  # running it differs has its own; what only the terminal client can do is `tui`.
  test "each client reads its own words where a row has them, and the neutral ones elsewhere" do
    by_name = fn entries -> Map.new(entries, &{&1["name"], &1}) end
    neutral = by_name.(Commands.builtins())
    tui = by_name.(Commands.for_client(Commands.builtins(), "tui"))
    desktop = by_name.(Commands.for_client(Commands.builtins(), "desktop"))

    assert tui["cancel"]["summary"] == "Stop a branch mid-turn and remove its window"
    assert tui["cancel"]["detail"] =~ "removes the window"
    assert desktop["cancel"]["summary"] == "Stop the agent mid-turn"
    refute desktop["cancel"]["detail"] =~ "window"
    assert neutral["cancel"]["summary"] == desktop["cancel"]["summary"]

    for client <- [tui, desktop], do: assert(client["sessions"]["summary"] == "Your sessions, newest first")
    assert tui["sessions"]["detail"] =~ "Enter switches the window"
    refute desktop["sessions"]["detail"] =~ "window"

    assert neutral["quit"]["availability"] == "tui"
    assert neutral["upload"]["availability"] == "tui"
    # A row with no words of a client's own is the same row for it.
    assert tui["goal"] == neutral["goal"]
    # A row from a harness before the maps reads as it was.
    old = Map.drop(neutral["cancel"], ~w(summaries details))
    assert Commands.for_client([old], "desktop") == [old]

    # HQ on the desktop is its sessions list, which names no plane by URL.
    assert desktop["hq"]["summary"] =~ "this computer's"
    refute desktop["hq"]["detail"] =~ "URL"
    assert tui["hq"]["detail"] =~ "Names a plane by URL"
    refute Map.has_key?(neutral["hq"], "availabilities")
    assert neutral["hq"]["availability"] == "always"
  end

  # troupe #956: the desktop app is signed in to one plane, so /hq there takes no address,
  # and its usage, arguments and example say so; the terminal client's still name one.
  test "a row a client types with other arguments carries that client's usage and example" do
    by_name = fn entries -> Map.new(entries, &{&1["name"], &1}) end
    neutral = by_name.(Commands.builtins())
    tui = by_name.(Commands.for_client(Commands.builtins(), "tui"))
    desktop = by_name.(Commands.for_client(Commands.builtins(), "desktop"))

    assert desktop["hq"]["usage"] == "/hq"
    assert desktop["hq"]["args"] == []
    assert desktop["hq"]["example"] == nil
    assert tui["hq"]["usage"] == "/hq [plane]"
    assert [%{"name" => "plane"}] = tui["hq"]["args"]
    assert tui["hq"]["example"] == "/hq https://troupe.example"
    # A row without the maps, and one from a harness before them, read as they were.
    assert desktop["goal"] == neutral["goal"]
    old = Map.drop(neutral["hq"], ~w(usages examples))
    assert [%{"usage" => "/hq [plane]"}] = Commands.for_client([old], "desktop")
  end

  # The branch and window commands, and the agent tree, have nothing in the desktop app to
  # act on, so it leaves them out as it leaves /quit; the terminal client still judges what
  # each needs there, as it did.
  test "the commands of branches, windows and the agent tree are the terminal client's, with its own needs kept" do
    by_name = fn entries -> Map.new(entries, &{&1["name"], &1}) end
    neutral = by_name.(Commands.builtins())
    tui = by_name.(Commands.for_client(Commands.builtins(), "tui"))
    desktop = by_name.(Commands.for_client(Commands.builtins(), "desktop"))

    for name <- ~w(dismiss merge discard observer worktree) do
      assert neutral[name]["availability"] == "tui", name
      assert desktop[name]["availability"] == "tui", name
    end

    assert tui["dismiss"]["availability"] == "window"
    assert tui["merge"]["availability"] == "local"
    assert tui["discard"]["availability"] == "local"
    assert tui["worktree"]["availability"] == "local"
    assert tui["observer"]["availability"] == "tui"
    # A row from a harness before the map reads as it was.
    old = Map.drop(neutral["merge"], ~w(availabilities))
    assert Commands.for_client([old], "tui") == [old]
  end

  test "the list comes grouped by section in the sections' order, agents in their own" do
    agents = [
      %Definition{
        name: "code",
        mode: :primary,
        prompt: "",
        description: "Edit in the checkout.\n\nAll tools."
      },
      %Definition{
        name: "plan",
        mode: :primary,
        prompt: "",
        description: "Investigate; read-only."
      }
    ]

    # No workspace, so no command a file defines, and no section for them.
    entries = Commands.list(agents: agents)
    sections = entries |> Enum.map(& &1["section"]) |> Enum.dedup()
    assert sections == Commands.sections() -- ["custom"]

    code = Enum.find(entries, &(&1["name"] == "code"))
    assert code["section"] == "agents"
    assert code["source"] == "agent"
    assert code["summary"] == "Edit in the checkout."
    assert code["detail"] == "Edit in the checkout.\n\nAll tools."
    assert code["usage"] == "/code <prompt>"
    assert [%{"name" => "prompt", "required" => true}] = code["args"]

    # The built-in agent commands come first in their section, then the agents.
    agents_section =
      entries |> Enum.filter(&(&1["section"] == "agents")) |> Enum.map(& &1["name"])

    assert agents_section == ["agents", "worktree", "workflow", "code", "plan"]
  end

  test "without agents the list is the built-ins" do
    assert Commands.list() == Commands.builtins()
  end

  describe "commands a file defines" do
    setup do
      base = Path.join(System.tmp_dir!(), "troupe-commands-#{System.unique_integer([:positive])}")
      workspace = Path.join(base, "workspace")
      user_dir = Path.join(base, "config/commands")
      File.mkdir_p!(Path.join(workspace, ".troupe/commands"))
      File.mkdir_p!(user_dir)
      on_exit(fn -> File.rm_rf!(base) end)
      %{workspace: workspace, user_dir: user_dir}
    end

    test "a workspace's .troupe/commands/review.md is /review, described and in a section of its own",
         ctx do
      File.write!(Path.join(ctx.workspace, ".troupe/commands/review.md"), """
      ---
      description: Review the change on this branch
      argument-hint: <what to look at>
      ---
      Review the change on this branch. Look hardest at $ARGUMENTS.
      """)

      entries = Commands.list(workspace: ctx.workspace, user_dir: ctx.user_dir)
      review = Enum.find(entries, &(&1["name"] == "review"))

      assert review, "/review is not in the table"
      assert Enum.sort(Map.keys(review)) == Enum.sort(["body" | @fields])
      assert review["section"] == "custom"
      assert review["source"] == "project"
      assert review["summary"] == "Review the change on this branch"
      assert review["usage"] == "/review <what to look at>"
      assert [%{"name" => "arguments", "required" => false, "kind" => "text"}] = review["args"]
      assert review["availability"] == "always"
      assert review["detail"] =~ "Review the change on this branch"

      assert review["detail"] =~
               Path.join([".troupe", "commands", "review.md"]) |> Troupe.Paths.display()

      # Its section comes after the agents and before quit.
      sections = entries |> Enum.map(& &1["section"]) |> Enum.dedup()
      assert sections == Commands.sections()
      assert Enum.take(sections, -3) == ["agents", "custom", "quit"]
    end

    # What a command sends is in its row (Decision 814), so a palette can show it before it
    # first runs: its description is the file's say-so, and only the body is what goes.
    test "a command a file defines carries its body, as the file has it", ctx do
      File.write!(Path.join(ctx.workspace, ".troupe/commands/review.md"), """
      ---
      description: Review the change on this branch
      ---
      Review the change on this branch.

      Look hardest at $ARGUMENTS.
      """)

      File.write!(Path.join(ctx.user_dir, "standup.md"), "Say what changed since yesterday.\n")

      entries = Commands.list(workspace: ctx.workspace, user_dir: ctx.user_dir)
      review = Enum.find(entries, &(&1["name"] == "review"))
      standup = Enum.find(entries, &(&1["name"] == "standup"))

      assert review["body"] == "Review the change on this branch.\n\nLook hardest at $ARGUMENTS."
      assert standup["body"] == "Say what changed since yesterday."

      # A built-in's row has no body: its client runs it, and it sends no prompt.
      refute Map.has_key?(Enum.find(entries, &(&1["name"] == "merge")), "body")
    end

    # The agent a file says it runs on, which command mode starts its branch on (TUI
    # Decision 155); a file that names none has no `agent` in its row.
    test "a command a file defines carries the agent its frontmatter names", ctx do
      File.write!(Path.join(ctx.workspace, ".troupe/commands/review.md"), """
      ---
      description: Review the change on this branch
      agent: plan
      ---
      Review the change on this branch.
      """)

      File.write!(Path.join(ctx.user_dir, "standup.md"), "Say what changed since yesterday.\n")

      entries = Commands.list(workspace: ctx.workspace, user_dir: ctx.user_dir)

      assert %{"agent" => "plan"} = Enum.find(entries, &(&1["name"] == "review"))
      refute Map.has_key?(Enum.find(entries, &(&1["name"] == "standup")), "agent")
    end

    test "a file without frontmatter is a command too, summarised by its first line", ctx do
      File.write!(
        Path.join(ctx.user_dir, "standup.md"),
        "Say what changed since yesterday.\n\nKeep it short.\n"
      )

      [standup] = Commands.defined(workspace: ctx.workspace, user_dir: ctx.user_dir)
      assert standup.name == "standup"
      assert standup.layer == :user

      entry =
        Enum.find(
          Commands.list(workspace: ctx.workspace, user_dir: ctx.user_dir),
          &(&1["name"] == "standup")
        )

      assert entry["source"] == "user"
      assert entry["summary"] == "Say what changed since yesterday."
      assert entry["usage"] == "/standup"
      assert entry["args"] == []
    end

    test "the workspace's command wins over the user's of the same name", ctx do
      File.write!(
        Path.join(ctx.user_dir, "review.md"),
        "---\ndescription: Mine\n---\nMy review.\n"
      )

      File.write!(
        Path.join(ctx.workspace, ".troupe/commands/review.md"),
        "---\ndescription: The team's\n---\nThe team's review.\n"
      )

      assert [%{name: "review", layer: :project, body: "The team's review."}] =
               Commands.defined(workspace: ctx.workspace, user_dir: ctx.user_dir)
    end

    test "a built-in's name, an alias or an agent's is not a command's, and a bad name is skipped",
         ctx do
      dir = Path.join(ctx.workspace, ".troupe/commands")

      for name <- ["merge", "q", "code", "Review", "two words", "empty"] do
        File.write!(Path.join(dir, name <> ".md"), "Do it.\n")
      end

      File.write!(Path.join(dir, "empty.md"), "---\ndescription: Nothing to send\n---\n")
      File.write!(Path.join(dir, "notes.txt"), "Not a command.\n")
      File.write!(Path.join(dir, "ok.md"), "Fine.\n")

      agents = [%Definition{name: "code", mode: :primary, prompt: "", description: "Edit."}]
      opts = [agents: agents, workspace: ctx.workspace, user_dir: ctx.user_dir]

      assert Enum.map(Commands.defined(opts), & &1.name) == ["ok"]

      entries = Commands.list(opts)
      names = Enum.flat_map(entries, &[&1["name"] | &1["aliases"]])
      assert names == Enum.uniq(names)
      assert Enum.find(entries, &(&1["name"] == "merge"))["source"] == "builtin"
      assert Enum.find(entries, &(&1["name"] == "code"))["source"] == "agent"
    end

    test "running one sends its body with $ARGUMENTS replaced, and keeps what was typed without one",
         ctx do
      File.write!(
        Path.join(ctx.user_dir, "fix.md"),
        "Fix $ARGUMENTS, then run the suite for $ARGUMENTS.\n"
      )

      File.write!(Path.join(ctx.user_dir, "tidy.md"), "Tidy the imports.\n")

      opts = [workspace: ctx.workspace, user_dir: ctx.user_dir]
      [fix, tidy] = Commands.defined(opts)

      assert Commands.expand(fix, "  the flaky test ") ==
               "Fix the flaky test, then run the suite for the flaky test."

      assert Commands.expand(fix, "") == "Fix , then run the suite for ."
      assert Commands.expand(tidy, "") == "Tidy the imports."
      assert Commands.expand(tidy, "in lib/") == "Tidy the imports.\n\nin lib/"
    end
  end
end
