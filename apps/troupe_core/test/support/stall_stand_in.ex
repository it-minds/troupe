defmodule Troupe.Test.StallStandIn do
  @moduledoc """
  A model provider on a loopback port that fails a call one way, to see what the call's
  `llm_error` says of it. `answer` is one of:

    * `:silent` — reads the request and sends nothing, not a byte
    * `:headers` — sends a 200's status and headers, then nothing more
    * `{:status, code}` — answers `code` with an error body, and closes

  `headers` are what the answer's headers carry besides its content type, pairs of name
  and value. The test process gets `{:stall_stand_in, :request, headers}` for each request,
  its headers as a map of lowercase name to value.
  """

  @doc "Start one. Options: `test` (the caller), `answer`, `headers`."
  @spec start(keyword()) :: map()
  def start(opts) do
    test = Keyword.get(opts, :test, self())
    answer = Keyword.fetch!(opts, :answer)
    headers = Keyword.get(opts, :headers, [])

    {:ok, listener} =
      :gen_tcp.listen(0, [
        :binary,
        active: false,
        packet: :raw,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, port} = :inet.port(listener)
    acceptor = spawn(fn -> accept(listener, test, answer, headers) end)
    :ok = :gen_tcp.controlling_process(listener, acceptor)

    %{base_url: "http://127.0.0.1:#{port}", listener: listener}
  end

  @spec stop(map()) :: :ok
  def stop(%{listener: listener}), do: :gen_tcp.close(listener)

  defp accept(listener, test, answer, headers) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        spawn(fn -> serve(socket, test, answer, headers) end)
        accept(listener, test, answer, headers)

      {:error, _closed} ->
        :ok
    end
  end

  defp serve(socket, test, answer, headers) do
    with {:ok, raw} <- read_request(socket, "") do
      [head | _body] = String.split(raw, "\r\n\r\n", parts: 2)
      [request_line | lines] = String.split(head, "\r\n")

      case String.split(request_line, " ") do
        ["POST", "/v1/" <> _rest | _version] ->
          send(test, {:stall_stand_in, :request, header_map(lines)})
          respond(socket, answer, headers)

        _other ->
          :gen_tcp.send(
            socket,
            "HTTP/1.1 404 Not Found\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
          )

          :gen_tcp.close(socket)
      end
    end
  end

  defp respond(socket, :silent, _headers), do: hold(socket)

  defp respond(socket, :headers, headers) do
    :ok =
      :gen_tcp.send(socket, [
        "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\n",
        lines(headers),
        "\r\n"
      ])

    hold(socket)
  end

  defp respond(socket, {:status, code}, headers) do
    body = Jason.encode!(%{"error" => %{"message" => "no such model"}})

    :gen_tcp.send(socket, [
      "HTTP/1.1 #{code} Error\r\ncontent-type: application/json\r\n",
      "content-length: #{byte_size(body)}\r\nconnection: close\r\n",
      lines(headers),
      "\r\n",
      body
    ])

    :gen_tcp.close(socket)
  end

  # Kept open, saying nothing, until the client goes.
  defp hold(socket) do
    case :gen_tcp.recv(socket, 0) do
      {:ok, _more} -> hold(socket)
      {:error, _closed} -> :gen_tcp.close(socket)
    end
  end

  defp lines(headers), do: Enum.map(headers, fn {name, value} -> [name, ": ", value, "\r\n"] end)

  defp header_map(lines) do
    Map.new(lines, fn line ->
      [name, value] = String.split(line, ":", parts: 2)
      {String.downcase(name), String.trim(value)}
    end)
  end

  defp read_request(socket, acc) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, data} ->
        acc = acc <> data
        if complete?(acc), do: {:ok, acc}, else: read_request(socket, acc)

      {:error, _reason} ->
        :error
    end
  end

  defp complete?(raw) do
    case String.split(raw, "\r\n\r\n", parts: 2) do
      [head, body] -> byte_size(body) >= content_length(head)
      _ -> false
    end
  end

  defp content_length(head) do
    head
    |> String.split("\r\n")
    |> Enum.find_value(0, fn line ->
      case String.split(String.downcase(line), ":", parts: 2) do
        ["content-length", value] -> String.to_integer(String.trim(value))
        _ -> nil
      end
    end)
  end
end
