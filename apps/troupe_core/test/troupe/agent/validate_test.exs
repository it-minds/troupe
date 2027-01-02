Code.require_file("../../support/fake_gateway.exs", __DIR__)

defmodule Troupe.Agent.ValidateTest do
  @moduledoc """
  An agent definition checked as it is saved (#503, Decision 841): each thing a file can
  get wrong that the loader forgives, as an error naming its field, and what cannot be
  checked here as a warning. Every built-in passes, since copying one is the common way
  to make an agent. The model is checked against the list the daemon keeps of what the
  provider serves (Decision 778), here a stand-in gateway on a loopback port.
  `async: false`: that list is in the config directory, which is process-global.
  """

  use ExUnit.Case, async: false

  alias Troupe.Agent.{Definitions, Validate}
  alias Troupe.Config
  alias Troupe.LLM.Catalog.Store
  alias Troupe.Protocol.AgentCheck
  alias Troupe.Test.FakeGateway

  defp check(source, opts \\ []), do: Validate.check(source, opts)
  defp fields(findings), do: Enum.map(findings, & &1.field)

  defp errors(source, opts \\ []), do: check(source, opts).errors

  defp with_model(model),
    do: "---\ndescription: x\nmode: primary\nmodel: #{model}\n---\nYou.\n"

  test "every built-in is a definition a person may save as it is" do
    for file <- Path.wildcard(Path.join(Definitions.builtin_dir(), "*.md")) do
      name = Path.basename(file, ".md")
      result = check(File.read!(file), name: name)
      assert result.ok, "#{name}: #{inspect(result.errors)}"
    end
  end

  # The plane checks a bundle's agents with the protocol's rules and no harness (#594), so
  # the tools it knows are the protocol's list: the harness's own, every one of them.
  test "the protocol's list of the harness's tools is the harness's" do
    assert AgentCheck.harness_tools() ==
             Enum.map(Troupe.Tools.builtins(), &elem(&1, 0))
  end

  # The plane says what a session's tools do about a call with no harness to ask, so the
  # protocol carries each built-in's default; this holds that table to the modules' own.
  test "the protocol's default permission for each of the harness's tools is the module's" do
    for {name, _mode} <- Troupe.Tools.builtins() do
      {:ok, module} = Troupe.Tools.fetch(name)
      assert AgentCheck.default_permission(name) == Troupe.Tool.default_permission(module), name
    end

    assert AgentCheck.default_permission("no_such_tool") == nil
  end

  # A tool a host installs only where it can (`publish_artifact` where artifacts are
  # reachable, `propose_rerun` where a proposal is made) is no built-in, so the list above
  # leaves it out; the protocol's scoped list must name it, or a right bundle is flagged.
  # Every tool a host here can install is checked against the two lists together, so one
  # added to the harness later fails this test until the protocol's list has it.
  test "the protocol's lists name every tool a host here can install" do
    tools = Application.get_env(:troupe_core, :extra_tools)
    artifacts = Application.get_env(:troupe_core, :artifacts)
    proposals = Application.get_env(:troupe_core, :proposals)

    channels = Application.get_env(:troupe_core, :channels)

    on_exit(fn ->
      Troupe.Channels.uninstall()
      Troupe.Artifacts.uninstall()
      Troupe.Proposals.uninstall()
      restore(:extra_tools, tools)
      restore(:artifacts, artifacts)
      restore(:proposals, proposals)
      restore(:channels, channels)
    end)

    :ok = Troupe.Artifacts.install(fn _params, _ctx -> {:error, :unused} end)

    :ok =
      Troupe.Proposals.install(fn _id, _proposal -> {:error, :unused} end, fn _, _, _ -> :ok end)

    :ok = Troupe.Channels.install(fn _params, _ctx -> {:error, :signed_out} end)

    # What the installs added to the host's extra tools, whichever session sees them.
    installed =
      (Application.get_env(:troupe_core, :extra_tools) -- List.wrap(tools))
      |> Enum.map(&Troupe.Tool.name/1)

    assert Enum.sort(installed) == ["post_to_channel", "propose_rerun", "publish_artifact"]

    # And every tool module core has that is no built-in is one of them or listed: a
    # conditional tool added to the harness later fails here until the protocol names it.
    {:ok, modules} = :application.get_key(:troupe_core, :modules)
    builtin = Enum.map(Troupe.Tools.builtins(), &elem(&1, 0))

    conditional =
      for module <- modules,
          match?("Elixir.Troupe.Tools." <> _, Atom.to_string(module)),
          Troupe.Tool in (module.module_info(:attributes)[:behaviour] || []),
          name = Troupe.Tool.name(module),
          name not in builtin,
          do: name

    assert installed -- conditional == []
    known = AgentCheck.harness_tools() ++ AgentCheck.scoped_tools()
    assert conditional -- known == []
  end

  defp restore(key, nil), do: Application.delete_env(:troupe_core, key)
  defp restore(key, value), do: Application.put_env(:troupe_core, key, value)

  # The same text answers the same findings whichever app checks it, where the harness
  # has nothing of its own to add: no model, no tool beyond its own.
  test "the daemon's check and the plane's are one" do
    text =
      "---\ndescription: x\nmode: primary\ntools: [read_file, reed_file]\n" <>
        "permissions:\n  shell: auto\n---\nYou.\n"

    assert check(text, name: "Bad") == AgentCheck.check(text, name: "Bad")
    refute check(text).ok
  end

  test "a key no agent has, a missing mode and a wrong one" do
    assert [%{field: "colour", message: colour}, %{field: "mode", message: missing}] =
             errors("---\ndescription: x\ncolour: blue\n---\nYou work.\n")

    assert colour =~ "not a key an agent has"
    assert missing =~ "mode is missing"

    assert [%{field: "mode", message: wrong}] =
             errors("---\ndescription: x\nmode: main\n---\nYou.\n")

    assert wrong =~ ~s(not "main")

    # A file with no frontmatter loads, as a subagent; saved, it says what it is.
    assert ["mode"] = fields(errors("Just a paragraph of instruction.\n"))
  end

  test "a tool that does not exist, with the nearest that do" do
    assert [%{field: "tools", message: message}] =
             errors("---\ndescription: x\nmode: primary\ntools:\n  - read_fil\n---\nYou.\n")

    assert message =~ "read_fil is not a tool"
    assert message =~ "read_file"
  end

  test "a permission that grants a tool the list leaves out never applies; a deny of one is fine" do
    source = """
    ---
    description: x
    mode: primary
    tools:
      - read_file
    permissions:
      shell: auto
      edit_file: ask
      write_file: deny
      read_file: sometimes
    ---
    You.
    """

    errors = errors(source)

    assert fields(errors) == [
             "permissions.edit_file",
             "permissions.read_file",
             "permissions.shell"
           ]

    assert Enum.find(errors, &(&1.field == "permissions.shell")).message =~ "never applies"

    assert Enum.find(errors, &(&1.field == "permissions.read_file")).message =~
             "auto, ask or deny"

    # With every tool, any known one may be granted; an unknown one may not.
    assert [%{field: "permissions.teleport"}] =
             errors(
               "---\ndescription: x\nmode: primary\npermissions:\n  shell: auto\n  teleport: ask\n---\nYou.\n"
             )
  end

  test "numbers, lists and switches of the wrong kind" do
    source = """
    ---
    description: x
    mode: subagent
    tools: some
    skills: 3
    max_turns: ten
    budget_share: 0
    override: maybe
    ---
    You.
    """

    assert fields(errors(source)) == ["tools", "skills", "max_turns", "budget_share", "override"]
  end

  test "a frontmatter that is not YAML, and a name an agent may not have" do
    assert [%{field: "frontmatter", message: message}] =
             errors("---\nmode: [primary\n---\nYou.\n")

    assert message =~ "not YAML"

    assert [%{field: "name"}] =
             errors("---\ndescription: x\nmode: primary\n---\nYou.\n", name: "Not A Name")
  end

  test "what cannot be checked here is a warning, and so is what is merely odd" do
    source = """
    ---
    mode: primary
    model: some-model
    tools:
      - read_file
      - mcp.tracker.search
      - client.open_editor
    budget_share: 2
    imported_from: ".claude/agents/x.md"
    imported_hash: "00"
    ---
    """

    result = check(source)
    assert result.ok

    assert fields(result.warnings) == [
             "tools",
             "tools",
             "model",
             "budget_share",
             "description",
             "prompt"
           ]
  end

  test "the parser's errors in words, as a file that does not load is listed with" do
    assert Validate.describe({:bad_mode, "main"}) =~ "mode must be primary, subagent or function"
    assert Validate.describe({:bad_permission, "shell", "yes"}) =~ "auto, ask or deny"
    assert Validate.describe(:eacces) =~ "cannot be read"
  end

  describe "the model, by what the provider serves" do
    setup do
      base = Path.join(System.tmp_dir!(), "troupe-validate-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(base, "config"))
      previous = System.get_env("TROUPE_CONFIG_HOME")
      System.put_env("TROUPE_CONFIG_HOME", Path.join(base, "config"))
      gateway = FakeGateway.start()

      on_exit(fn ->
        FakeGateway.stop(gateway)
        System.put_env("TROUPE_CONFIG_HOME", previous)
        File.rm_rf!(base)
      end)

      config = %Config{
        provider: "openai",
        base_url: gateway.base_url,
        api_key: FakeGateway.key(),
        model: "qwen3-235b",
        small_model: "qwen3.6-35b"
      }

      %{config: config}
    end

    test "unchecked until the provider has listed its models here, then served or not", %{
      config: config
    } do
      assert %{ok: true, warnings: [%{field: "model", message: unchecked}]} =
               check(with_model("qwen3.5"), config: config)

      assert unchecked =~ "not checked"

      {:ok, _catalog, []} = Store.refresh(config)

      assert [%{field: "model", message: message}] = errors(with_model("qwen3.5"), config: config)
      assert message =~ "qwen3.5 is not a model the provider serves"
      assert message =~ "qwen3.6-35b"

      assert %{ok: true, warnings: []} = check(with_model("qwen3-235b"), config: config)
      # An alias is the model the configuration names for it.
      assert %{ok: true, warnings: []} = check(with_model("cheap"), config: config)
    end

    test "without a configuration, the model is a warning" do
      assert %{ok: true, warnings: [%{field: "model"}]} = check(with_model("anything"))
    end
  end
end
