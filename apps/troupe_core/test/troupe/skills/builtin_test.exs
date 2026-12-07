defmodule Troupe.Skills.BuiltinTest do
  @moduledoc """
  The skills Troupe ships (#1352, #1480): `web-app-artifact` and `mcp-apps-view` are offered
  to every agent where `publish_artifact` is, and nowhere else; the first says what it needs
  to run, the second needs nothing; each is the lowest layer, so a bundle's skill of its name
  and, on a laptop, the person's own replace it, while on a pod it beats the working copy's as
  the built-in agents do; and a turn's hold writes and restores it as one Troupe ships. Each
  test of `web-app-artifact` reads only its own entries out of what is offered.

  `async: false`: these install where artifacts go (`Troupe.Artifacts`), which is the
  application's environment.
  """

  use Troupe.SessionCase, async: false

  alias Troupe.Agent.{Definition, Hold}
  alias Troupe.Skills

  @name "web-app-artifact"
  @view "mcp-apps-view"

  setup do
    tools = Application.get_env(:troupe_core, :extra_tools)

    on_exit(fn ->
      Application.delete_env(:troupe_core, :artifacts)
      Application.delete_env(:troupe_core, :artifacts_ready)

      if tools,
        do: Application.put_env(:troupe_core, :extra_tools, tools),
        else: Application.delete_env(:troupe_core, :extra_tools)
    end)

    :ok
  end

  defp publishing!, do: :ok = Troupe.Artifacts.install(fn _params, _ctx -> {:error, :unused} end)

  defp plain, do: %Definition{name: "build", mode: :primary, prompt: ""}

  defp names(skills), do: skills |> only() |> Enum.map(&{&1.name, &1.layer})

  # The entries of `@name`, out of all Troupe ships.
  defp only(skills, name \\ @name), do: Enum.filter(skills, &(&1.name == name))

  # A directory standing in for `PATH` that holds `programs`, each a file that runs.
  defp path_with(context, programs) do
    dir = Path.join(context.base, Enum.join(["bin" | programs], "-"))
    File.mkdir_p!(dir)

    for program <- programs do
      file = Path.join(dir, program)
      File.write!(file, "#!/bin/sh\n")
      File.chmod!(file, 0o755)
    end

    dir
  end

  defp write(dir, relative, text) do
    path = Path.join(dir, relative)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
  end

  test "it is shipped with Troupe and says what it needs" do
    manifest = Path.join([Skills.builtin_dir(), @name, "SKILL.md"])
    assert {:ok, text} = File.read(manifest)
    assert text =~ "requires: [node, npm]"
  end

  test "it is not offered where publish_artifact is not" do
    refute Troupe.Artifacts.reachable?()
    assert Skills.available(nil, plain()) == []
    assert Skills.tools(nil, plain()) == []
  end

  test "where publish_artifact is, every agent is offered it, and the skill tool reads it",
       context do
    publishing!()
    bin = path_with(context, ["node", "npm"])

    assert [%{name: @name, layer: :builtin, missing: []}] =
             only(Skills.available(nil, plain(), nil, path: bin))

    assert Skills.prompt_section(nil, plain(), nil, path: bin) =~ "- #{@name}: Build a web app"

    [tool] = Skills.tools(nil, plain(), nil, path: bin)
    assert {:ok, body, %{fields: %{"skill" => @name}}} = tool.run.(%{"name" => @name}, nil)
    assert body =~ ~s("react": "19.3.1")
    assert body =~ "anything outside this set is not installed here and will not load"
    refute body =~ "Files:"
  end

  test "without node and npm it is left out, not listed as one that cannot run here", context do
    publishing!()
    empty = path_with(context, [])

    assert only(Skills.found(nil, nil, path: empty).local) == []
    refute Skills.prompt_section(nil, plain(), nil, path: empty) =~ @name
    assert only(Skills.available(nil, plain(), nil, path: empty)) == []

    bin = path_with(context, ["node", "npm"])

    assert [%{name: @name, layer: :builtin, missing: []}] =
             only(Skills.found(nil, nil, path: bin).local)
  end

  test "a skill of the person's own that cannot run is still listed so", context do
    publishing!()

    write(
      context.workspace,
      ".troupe/skills/deck/SKILL.md",
      "---\nname: deck\ndescription: A deck\nrequires: [node]\n---\nBuild it."
    )

    empty = path_with(context, [])

    assert [%{name: "deck", layer: :workspace, missing: ["node"]}] =
             only(Skills.found(nil, context.workspace, path: empty).local, "deck")
  end

  test "on a laptop the person's own skill of its name replaces it", context do
    publishing!()

    write(
      context.workspace,
      ".troupe/skills/#{@name}/SKILL.md",
      "---\nname: #{@name}\ndescription: Ours\n---\nOur way."
    )

    assert [{@name, :workspace}] = names(Skills.available(nil, plain(), context.workspace))
    assert Skills.skipped(nil, context.workspace) == []
  end

  test "a bundle's skill of its name replaces it", context do
    publishing!()
    dir = Path.join(context.base, "bundles/sha256-web")
    write(dir, "skills/#{@name}/SKILL.md", "---\nname: #{@name}\ndescription: Ours\n---\nOurs.")
    bundle = %{version: 1, hash: "sha256:web", channel: "stable", dir: dir}

    assert [{@name, :bundle}] =
             names(
               Skills.available(bundle, %Definition{
                 name: "build",
                 mode: :primary,
                 prompt: "",
                 skills: :all
               })
             )

    assert only(Skills.available(bundle, plain())) == []
  end

  test "on a pod it beats the working copy's of its name, which is listed as skipped", context do
    publishing!()
    dir = Path.join(context.base, "bundles/sha256-empty")
    File.mkdir_p!(dir)
    bundle = %{version: 1, hash: "sha256:empty", channel: "stable", dir: dir}

    write(
      context.workspace,
      ".troupe/skills/#{@name}/SKILL.md",
      "---\nname: #{@name}\ndescription: The repository's\n---\nMine."
    )

    bin = path_with(context, ["node", "npm"])

    assert [{@name, :builtin}] =
             names(Skills.available(bundle, plain(), context.workspace, path: bin))

    assert [%{kind: :skill, name: @name, reason: reason}] =
             Skills.skipped(bundle, context.workspace, path: bin)

    assert reason =~ "#{@name} is a skill Troupe ships"

    allowed = Map.put(bundle, :repository_overrides, true)

    assert [{@name, :workspace}] =
             names(Skills.available(allowed, plain(), context.workspace, path: bin))

    # Left out for want of node, it takes nothing from the working copy's.
    empty = path_with(context, [])

    assert [{@name, :workspace}] =
             names(Skills.available(bundle, plain(), context.workspace, path: empty))

    assert Skills.skipped(bundle, context.workspace, path: empty) == []
  end

  test "a turn's hold writes it as one Troupe ships and restores it so", context do
    publishing!()
    found = Skills.found(nil, nil, path: path_with(context, ["node", "npm"]))
    assert [%{name: @name, layer: :builtin}] = only(found.local)

    hold = Hold.to_json([], found)

    assert [%{"layer" => "builtin"}] =
             Enum.filter(hold["skills"]["local"], &(&1["name"] == @name))

    assert {:ok, [], folded, _hold} = Hold.fold(hold, nil)
    assert [{@name, :builtin}] = folded |> Skills.offered(plain()) |> names()
  end

  describe "mcp-apps-view" do
    test "it is shipped with Troupe and needs no program" do
      manifest = Path.join([Skills.builtin_dir(), @view, "SKILL.md"])
      assert {:ok, text} = File.read(manifest)
      assert text =~ "name: #{@view}"
      refute text =~ "requires:"
    end

    test "it is offered where publish_artifact is, and not where it is not", context do
      empty = path_with(context, [])
      assert only(Skills.available(nil, plain(), nil, path: empty), @view) == []

      publishing!()

      assert [%{name: @view, layer: :builtin, missing: []}] =
               only(Skills.available(nil, plain(), nil, path: empty), @view)

      [tool] = Skills.tools(nil, plain(), nil, path: empty)
      assert {:ok, body, %{fields: %{"skill" => @view}}} = tool.run.(%{"name" => @view}, nil)
      assert body =~ "ui/notifications/initialized"
      assert body =~ "/_bridge.js"
    end

    test "a bundle's skill of its name replaces it", context do
      publishing!()
      dir = Path.join(context.base, "bundles/sha256-view")
      write(dir, "skills/#{@view}/SKILL.md", "---\nname: #{@view}\ndescription: Ours\n---\nOurs.")
      bundle = %{version: 1, hash: "sha256:view", channel: "stable", dir: dir}
      every = %Definition{name: "build", mode: :primary, prompt: "", skills: :all}

      assert [%{name: @view, layer: :bundle}] = only(Skills.available(bundle, every), @view)
    end
  end
end
