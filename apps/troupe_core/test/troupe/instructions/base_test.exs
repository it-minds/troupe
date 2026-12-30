defmodule Troupe.Instructions.BaseTest do
  @moduledoc """
  The base instruction every agent carries: Troupe's own where nothing says otherwise, a
  deployment's `instructions.base` in its place, none where that is empty, the session's
  bundle before the config, and subagents as well as the main agent.
  """

  use Troupe.SessionCase, async: true

  alias Troupe.Agent.Definitions
  alias Troupe.Bench.Model
  alias Troupe.Instructions.Harness

  @preamble "# The base every agent here has"

  test "a custom agent's first prompt carries the base", context do
    write_file(
      context,
      ".troupe/agents/terse.md",
      "---\nmode: primary\n---\nAnswer in one word.\n"
    )

    %{fake: fake} = run(context, agent: "terse")
    prompt = Model.prompt_text(hd(Fake.requests(fake)))

    assert prompt =~ "Answer in one word."
    assert prompt =~ @preamble
    assert prompt =~ Harness.shipped()
  end

  test "a subagent carries the base, without what is open", context do
    %{session: session, fake: fake} =
      run(context,
        steps: [
          {:tools, [{"delegate", brief("general", "look around")}]},
          {:text_and_tools, "Looked.", [{"finish", finished("looked")}]},
          {:text, "done"}
        ]
      )

    [_root, child | _] = Fake.requests(fake)
    prompt = Model.prompt_text(child)

    assert prompt =~ @preamble
    assert prompt =~ Harness.shipped()
    refute prompt =~ "Open in this session"

    loaded = events_of_type(session.id, :instructions_loaded)
    assert [_root, _child] = loaded
    child_files = Enum.find(loaded, &(&1.agent != ["root"])).data
    assert child_files["base"] == "shipped"
    refute Map.has_key?(hd(child_files["files"]), "open")
  end

  test "a base of its own replaces Troupe's, and the open lines stay", context do
    %{session: session, fake: fake} =
      run(context, config_overrides: [instructions_base: "Cite the ticket in every change."])

    prompt = Model.prompt_text(hd(Fake.requests(fake)))

    assert prompt =~ @preamble
    assert prompt =~ "Cite the ticket in every change."
    refute prompt =~ "# Where a file goes"
    refute prompt =~ "# How work is done"
    assert prompt =~ "Open in this session:\n- where the organisation keeps files:"
    assert base_logged(session) == "deployment"
  end

  test "an empty base is none", context do
    %{session: session, fake: fake} = run(context, config_overrides: [instructions_base: "  "])
    prompt = Model.prompt_text(hd(Fake.requests(fake)))

    refute prompt =~ @preamble
    refute prompt =~ "Open in this session"
    assert base_logged(session) == "none"
  end

  test "an empty base keeps the lines about reruns" do
    open = %{
      file_tools: [],
      artifact: :none,
      where: :pod,
      reruns: [%{"name" => "daily", "title" => "Daily", "schedule" => "every day"}]
    }

    text = Harness.text("", open)
    assert text =~ "Already scheduled from this session"
    refute text =~ "Open in this session"
    assert Harness.text("", %{open | reruns: []}) == ""
    assert Harness.text("", nil) == ""
  end

  test "the session's bundle wins over the config", context do
    dir = Path.join(context.base, "bundle")
    File.mkdir_p!(Path.join(dir, "instructions"))
    File.write!(Path.join([dir, "instructions", "base.md"]), "The toolkit's base.")
    bundle = %{version: 1, hash: "sha256:toolkit", channel: "default", dir: dir}

    %{fake: fake} =
      run(context, bundle: bundle, config_overrides: [instructions_base: "The file's base."])

    prompt = Model.prompt_text(hd(Fake.requests(fake)))

    assert prompt =~ "The toolkit's base."
    refute prompt =~ "The file's base."

    # A bundle that says nothing leaves the config's.
    File.rm_rf!(Path.join(dir, "instructions"))

    %{fake: fake} =
      run(context, bundle: bundle, config_overrides: [instructions_base: "The file's base."])

    assert Model.prompt_text(hd(Fake.requests(fake))) =~ "The file's base."
  end

  test "the shipped base is short, and names only tools there are" do
    base = Harness.shipped()
    assert base |> String.split() |> length() <= 260

    tools = Enum.map(Troupe.Tools.builtins(), &elem(&1, 0))
    named = for [_, word] <- Regex.scan(~r/`([a-z_]+)`/, base), do: word
    assert "delegate" in named and "todo_write" in named
    # `agent`, `name` and `prompt` are a workflow step's fields, not tools.
    assert named -- (tools ++ ~w(agent name prompt)) == []

    refute File.exists?(Path.join(Definitions.builtin_dir(), "base.md"))
  end

  defp run(context, opts) do
    opts = Keyword.put_new(opts, :steps, [{:text, "ok"}])
    %{session: session} = started = start_session(context, opts)
    Troupe.subscribe(session.id)
    Troupe.send_input(session.id, "hello")
    await_event(session.id, :turn_ended, 10_000)
    started
  end

  defp base_logged(session), do: hd(events_of_type(session.id, :instructions_loaded)).data["base"]
end
