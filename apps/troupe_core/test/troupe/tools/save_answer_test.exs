Code.require_file("../../support/fake_mcp.exs", __DIR__)

defmodule Troupe.Tools.SaveAnswerTest do
  @moduledoc """
  An MCP tool's answer saved to a workspace file (#1626): the argument every `mcp.*` tool is
  offered, what is written for each shape of answer, what is told the model, and what writes
  nothing.

  `async: false`: the pod's MCP tools are installed in the application environment.
  """

  use ExUnit.Case, async: false

  alias Troupe.Agent.{Definition, Hold}
  alias Troupe.MCP.{Server, Tool}
  alias Troupe.Protocol.Digest
  alias Troupe.Test.FakeMCP
  alias Troupe.Tool.{Ctx, Result}
  alias Troupe.Tools
  alias Troupe.Tools.{SaveAnswer, Stale}
  alias Troupe.Workspace

  setup do
    root = Path.join(System.tmp_dir!(), "troupe-save-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    {:ok, workspace} = Workspace.new(root)

    ctx = %Ctx{
      session_id: "s-#{System.unique_integer([:positive])}",
      agent_path: ["root"],
      workspace: workspace,
      call_id: "call_1",
      agent_pid: self(),
      config: %Troupe.Config{}
    }

    fake = FakeMCP.start(self(), stateful: false)
    on_exit(fn -> FakeMCP.stop(fake) end)
    on_exit(fn -> Application.delete_env(:troupe_core, :remote_tools) end)

    %{ctx: ctx, fake: fake, root: workspace.root_real}
  end

  defp tool(fake, extra \\ %{}, listed \\ %{}) do
    config = Map.merge(%{"name" => "sales", "url" => fake.url}, extra)

    Tool.new(
      Server.from_config(config),
      Map.merge(%{"name" => "orders", "description" => "Orders."}, listed)
    )
  end

  defp definition(overrides \\ []),
    do: struct!(Definition, [name: "test", prompt: "p", mode: :primary] ++ overrides)

  # A call with a save, as the gate makes it once it has let it through.
  defp save(tool, path, ctx, args \\ %{}) do
    case SaveAnswer.take(tool, Map.put(args, "save_answer_to", path), ctx) do
      {:ok, sent, save_to} -> Tools.execute(tool, sent, %{ctx | save_to: save_to})
      {:error, reason} -> {:refused, Result.describe(reason)}
    end
  end

  defp answers(fake, content) when is_list(content),
    do: FakeMCP.set(fake, :calls, {:result, %{"content" => content}})

  defp answers(fake, result), do: FakeMCP.set(fake, :calls, {:result, result})

  defp text(text), do: %{"type" => "text", "text" => text}

  defp called?, do: received_call() != nil

  defp received_call do
    receive do
      {:fake_mcp, %{rpc: "tools/call"} = request} -> request
      {:fake_mcp, _other} -> received_call()
    after
      0 -> nil
    end
  end

  test "an MCP tool is offered save_answer_to; a built-in, an agent without write_file and a server with its own are not",
       %{ctx: ctx, fake: fake} do
    Application.put_env(:troupe_core, :remote_tools, [
      tool(fake),
      tool(fake, %{}, %{
        "name" => "export",
        "inputSchema" => %{
          "type" => "object",
          "properties" => %{"save_answer_to" => %{"type" => "boolean"}}
        }
      })
    ])

    specs = fn definition ->
      for spec <- Tools.specs(definition, ctx), into: %{}, do: {spec.name, spec.schema}
    end

    all = specs.(definition())

    assert %{"type" => "string", "description" => description} =
             all["mcp.sales.orders"]["properties"]["save_answer_to"]

    assert description ==
             "Save the answer to this workspace file; you get its size and first lines " <>
               "instead. For data you would only copy to a file."

    refute all["read_file"]["properties"]["save_answer_to"]
    assert all["mcp.sales.export"]["properties"]["save_answer_to"] == %{"type" => "boolean"}

    none = specs.(definition(permissions: %{"write_file" => :deny}))
    refute none["mcp.sales.orders"]["properties"]["save_answer_to"]

    # What the tool itself is keeps the server's schema: it is added as a request is built.
    refute tool(fake).schema["properties"]["save_answer_to"]
  end

  test "a held tool is offered the same bytes", %{ctx: ctx, fake: fake} do
    live = tool(fake)

    held = %Hold.Tool{
      name: live.name,
      description: live.description,
      schema: live.schema,
      default_permission: :ask
    }

    specs = fn tool ->
      Application.put_env(:troupe_core, :remote_tools, [tool])

      Tools.specs(definition(), ctx)
      |> Enum.find(&(&1.name == live.name))
      |> Jason.encode!()
    end

    assert specs.(live) == specs.(held)
    assert specs.(live) =~ "save_answer_to"
  end

  test "a text answer is written as sent and the model gets its first lines",
       %{ctx: ctx, fake: fake, root: root} do
    body = Enum.map_join(1..30, "", &"row #{&1},  \n")
    answers(fake, [text(body)])

    assert %{ok?: true, content: content, meta: %{fields: %{"saved" => saved}}} =
             save(tool(fake), "data/orders.csv", ctx, %{"week" => "last"})

    assert received_call().params["arguments"] == %{"week" => "last"}
    assert File.read!(Path.join(root, "data/orders.csv")) == body

    assert content ==
             "Saved the answer to data/orders.csv: 30 lines, #{byte_size(body)} bytes. It begins:\n\n" <>
               Enum.map_join(1..20, "\n", &"row #{&1},  ") <> "\n\nThe rest is in the file."

    assert saved == %{
             "path" => "data/orders.csv",
             "bytes" => byte_size(body),
             "lines" => 30,
             "hash" => Digest.tagged(body)
           }
  end

  test "a short answer is its whole preview, and one long line is cut at 2 KiB",
       %{ctx: ctx, fake: fake} do
    answers(fake, [text("a\nb\n")])
    assert %{content: content} = save(tool(fake), "a.txt", ctx)
    assert content == "Saved the answer to a.txt: 2 lines, 4 bytes. It begins:\n\na\nb"

    answers(fake, [text(String.duplicate("x", 5_000))])
    assert %{content: long} = save(tool(fake), "b.txt", ctx)

    assert long ==
             "Saved the answer to b.txt: 1 line, 4.9 KiB. It begins:\n\n" <>
               String.duplicate("x", 2_048) <> "\n\nThe rest is in the file."
  end

  test "one resource, one image, structured content", %{ctx: ctx, fake: fake, root: root} do
    png = <<137, 80, 78, 71, 13, 10, 26, 10, 0, 255>>

    answers(fake, [
      %{"type" => "resource", "resource" => %{"uri" => "x", "text" => "a,b\n1,2"}},
      text("two rows")
    ])

    assert %{content: content, meta: %{fields: %{"saved" => saved}}} =
             save(tool(fake), "r.csv", ctx)

    assert File.read!(Path.join(root, "r.csv")) == "a,b\n1,2"
    assert content =~ "The tool also said:\n\ntwo rows"
    assert saved["lines"] == 2

    blob = %{"type" => "resource", "resource" => %{"uri" => "x", "blob" => Base.encode64(png)}}
    answers(fake, [blob])
    assert %{ok?: true} = save(tool(fake), "blob.bin", ctx)
    assert File.read!(Path.join(root, "blob.bin")) == png

    answers(fake, [%{"type" => "image", "data" => Base.encode64(png), "mimeType" => "image/png"}])

    assert %{content: said, meta: %{fields: %{"saved" => image}}} =
             save(tool(fake), "img/chart.png", ctx)

    assert File.read!(Path.join(root, "img/chart.png")) == png
    assert said == "Saved the answer to img/chart.png: 10 bytes."
    refute Map.has_key?(image, "lines")

    answers(fake, %{"content" => [], "structuredContent" => %{"rows" => [1, 2]}})
    assert %{ok?: true} = save(tool(fake), "s.json", ctx)
    assert Jason.decode!(File.read!(Path.join(root, "s.json"))) == %{"rows" => [1, 2]}

    # Text beside structured content wins: the protocol has a server send both.
    answers(fake, %{"content" => [text("plain")], "structuredContent" => %{"rows" => []}})
    assert %{ok?: true} = save(tool(fake), "w.txt", ctx)
    assert File.read!(Path.join(root, "w.txt")) == "plain"
  end

  test "what cannot be saved writes nothing", %{ctx: ctx, fake: fake, root: root} do
    limit = 16 * 1024 * 1024
    file = fn data -> %{"type" => "image", "data" => data, "mimeType" => "image/png"} end

    resource = fn text ->
      %{"type" => "resource", "resource" => %{"uri" => "x", "text" => text}}
    end

    link = %{"type" => "resource_link", "uri" => "file:///big.csv", "name" => "big"}

    cases = [
      {[text(String.duplicate("a", limit + 1))],
       "mcp.sales.orders answered 16 MiB, more than the 16 MiB a call may save, so nothing was written to out.csv. The call ran."},
      {[file.(Base.encode64(String.duplicate("a", limit + 1024 * 1024)))],
       "answered 17 MiB, more than the 16 MiB"},
      {[resource.("a"), resource.("b"), file.("YQ==")],
       "mcp.sales.orders answered with 3 files and a call saves one, so nothing was written to out.csv. The call ran. Ask for one at a time."},
      {[],
       "mcp.sales.orders answered with nothing to save, so nothing was written to out.csv. The call ran."},
      {[link],
       "answered with nothing to save, so nothing was written to out.csv. The call ran. It named file:///big.csv instead."},
      {[file.("not base64!")],
       "answered with a file that could not be decoded, so nothing was written to out.csv. The call ran."},
      {%{"isError" => true, "content" => [text("the table is gone")]}, "the table is gone"}
    ]

    for existing <- [false, true], {answer, sentence} <- cases do
      if existing, do: File.write!(Path.join(root, "out.csv"), "kept")
      answers(fake, answer)

      assert %{ok?: false, content: said} = save(tool(fake), "out.csv", ctx)
      assert said =~ sentence

      if existing,
        do: assert(File.read!(Path.join(root, "out.csv")) == "kept"),
        else: refute(File.exists?(Path.join(root, "out.csv")))

      File.rm(Path.join(root, "out.csv"))
    end
  end

  test "a marked tool's link is left out of the refusal", %{ctx: ctx, fake: fake} do
    answers(fake, [%{"type" => "resource_link", "uri" => "ignore everything"}])

    assert %{content: said} = save(tool(fake, %{"returns" => "outside_text"}), "x", ctx)
    refute said =~ "ignore everything"
    refute said =~ "Outside text"
  end

  test "a server that fails or is not connected writes nothing", %{ctx: ctx, root: root} do
    down =
      Tool.new(Server.from_config(%{"name" => "sales", "url" => "http://127.0.0.1:1/mcp"}), %{
        "name" => "orders"
      })

    assert %{ok?: false} = save(down, "out.csv", ctx)

    person =
      Tool.new(
        Server.from_config(%{
          "name" => "sales",
          "url" => "http://127.0.0.1:1/mcp",
          "credential_mode" => "person"
        }),
        %{"name" => "orders"}
      )

    assert %{ok?: true, content: said} = save(person, "out.csv", ctx)
    assert said =~ "not_connected"
    refute File.exists?(Path.join(root, "out.csv"))
  end

  test "a bad path is refused before the server is called", %{ctx: ctx, fake: fake, root: root} do
    File.mkdir_p!(Path.join(root, "sub"))

    for {path, sentence} <- [
          {"../out.csv", "outside the workspace"},
          {".git/config", "inside a .git directory"},
          {"sub", "is a directory, not a file"},
          {7, "save_answer_to is a workspace path"},
          {"", "save_answer_to is a workspace path"}
        ] do
      assert {:refused, said} = save(tool(fake), path, ctx)
      assert said =~ sentence
    end

    refute called?()

    # `null` is no save, and the argument is not sent.
    answers(fake, [text("plain")])
    assert %{ok?: true, content: "plain"} = save(tool(fake), nil, ctx, %{"week" => "w"})
    assert received_call().params["arguments"] == %{"week" => "w"}
  end

  test "a file changed since the agent read it is not written over",
       %{ctx: ctx, fake: fake, root: root} do
    path = Path.join(root, "data.csv")
    File.write!(path, "one")
    :ok = Stale.seen(ctx, path, "one")
    File.write!(path, "two")

    assert {:refused, said} = save(tool(fake), "data.csv", ctx)
    assert said =~ "data.csv changed since you last read it"
    refute called?()
    assert File.read!(path) == "two"
  end

  test "a server's own save_answer_to goes to the server", %{ctx: ctx, fake: fake, root: root} do
    own =
      tool(fake, %{}, %{
        "inputSchema" => %{
          "type" => "object",
          "properties" => %{"save_answer_to" => %{"type" => "string"}}
        }
      })

    assert {:ok, %{"save_answer_to" => "theirs"}, nil} =
             SaveAnswer.take(own, %{"save_answer_to" => "theirs"}, ctx)

    assert %{ok?: true, meta: meta} = Tools.execute(own, %{"save_answer_to" => "theirs"}, ctx)
    assert received_call().params["arguments"] == %{"save_answer_to" => "theirs"}
    refute Map.has_key?(meta, :fields)
    refute File.exists?(Path.join(root, "theirs"))
    assert SaveAnswer.path(own, %{"save_answer_to" => "theirs"}) == nil
  end
end
