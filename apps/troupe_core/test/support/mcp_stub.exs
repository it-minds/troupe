# A stdio MCP server for the tests: one tool, `greet`, and its `ui://` view (MCP Apps),
# answered from these few lines.
# Run as `elixir mcp_stub.exs`; reads newline-delimited JSON-RPC on stdin, answers on
# stdout, exits when stdin closes — which is the contract an MCP server has.

defmodule McpStub do
  # `greet`'s view: a page that asks the host for `ui/initialize`, shows the greeting the
  # host hands it, and greets somebody else through the host when its button is pressed.
  @view """
  <!doctype html><html><head><title>Greeting</title></head><body>
  <p id="said">Waiting for the host.</p><button id="again">Greet Bo</button>
  <script>
  let next = 1;
  const ask = (method, params) => parent.postMessage({ jsonrpc: "2.0", id: next++, method, params }, "*");
  addEventListener("message", (e) => {
    const m = e.data;
    if (m.id === 1) parent.postMessage({ jsonrpc: "2.0", method: "ui/notifications/initialized" }, "*");
    if (m.method === "ui/notifications/tool-result" || (m.id > 1 && m.result)) {
      document.getElementById("said").textContent = (m.params || m.result).content[0].text;
    }
  });
  document.getElementById("again").onclick = () => ask("tools/call", { name: "greet", arguments: { name: "Bo" } });
  ask("ui/initialize", { protocolVersion: "2026-01-26", appInfo: { name: "stub", version: "1" }, appCapabilities: {} });
  </script></body></html>
  """

  def loop do
    case IO.gets("") do
      :eof -> :ok
      {:error, _} -> :ok
      line -> line |> String.trim() |> handle() |> then(fn _ -> loop() end)
    end
  end

  defp handle(""), do: :ok

  defp handle(line) do
    case decode(line) do
      {:ok, %{"id" => id, "method" => "initialize"}} ->
        reply(id, %{
          "protocolVersion" => "2025-06-18",
          "capabilities" => %{"tools" => %{}},
          "serverInfo" => %{"name" => "stub", "version" => "1"}
        })

      {:ok, %{"id" => id, "method" => "tools/list"}} ->
        reply(id, %{
          "tools" => [
            %{
              "name" => "greet",
              "title" => "Greet someone",
              "description" => "Says hello",
              "annotations" => %{"readOnlyHint" => true},
              # Its view, by the MCP Apps extension: the page above.
              "_meta" => %{"ui" => %{"resourceUri" => "ui://stub/greeting"}},
              "inputSchema" => %{
                "type" => "object",
                "properties" => %{"name" => %{"type" => "string"}}
              }
            }
          ]
        })

      {:ok, %{"id" => id, "method" => "tools/call", "params" => %{"name" => "greet"} = params}} ->
        name = get_in(params, ["arguments", "name"]) || "world"

        if name == "nobody" do
          reply(id, %{
            "isError" => true,
            "content" => [%{"type" => "text", "text" => "nobody to greet"}]
          })
        else
          reply(id, %{"content" => [%{"type" => "text", "text" => "Hello, #{name}!"}]})
        end

      {:ok, %{"id" => id, "method" => "resources/read", "params" => %{"uri" => "ui://stub/greeting" = uri}}} ->
        reply(id, %{
          "contents" => [
            %{
              "uri" => uri,
              "mimeType" => "text/html;profile=mcp-app",
              "text" => @view,
              "_meta" => %{"ui" => %{"csp" => %{"connectDomains" => ["https://api.example.test"]}}}
            }
          ]
        })

      {:ok, %{"id" => id, "method" => method}} ->
        IO.puts(
          encode(%{
            "jsonrpc" => "2.0",
            "id" => id,
            "error" => %{"code" => -32_601, "message" => "no such method #{method}"}
          })
        )

      _ ->
        :ok
    end
  end

  defp reply(id, result),
    do: IO.puts(encode(%{"jsonrpc" => "2.0", "id" => id, "result" => result}))

  defp encode(term), do: term |> :json.encode() |> IO.iodata_to_binary()

  defp decode(line) do
    {:ok, :json.decode(line)}
  rescue
    _ -> :error
  end
end

McpStub.loop()
