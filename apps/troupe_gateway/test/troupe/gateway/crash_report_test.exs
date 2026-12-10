defmodule Troupe.Gateway.CrashReportTest do
  @moduledoc """
  What a crash report of the daemon's link to the plane and of a client's connection prints
  (#1539). The link holds the person's token for the plane; a connection holds the bearer a
  WebSocket sent, the daemon's own loopback token in its endpoint, and whatever line is
  half-read into its buffer, which can be an `initialize` with a token in it. None of them
  is printed, inspected or through `format_status/1`.
  """

  use ExUnit.Case, async: true

  alias Troupe.Gateway.{Connection, Plane}
  alias Troupe.Protocol.Endpoint

  @plane_token "plane-token-1d7e3a"
  @bearer "bearer-token-6b90c2"
  @loopback_token "loopback-token-a43f15"
  @buffered ~s({"method":"initialize","params":{"auth":{"token":"buffered-token-e5c8d1")
  @secrets [@plane_token, @bearer, @loopback_token, "buffered-token-e5c8d1"]

  defp printed(value), do: inspect(value, limit: :infinity, printable_limit: :infinity)

  defp refute_secrets(text) do
    for secret <- @secrets, do: refute(text =~ secret, "#{secret} was printed:\n#{text}")
  end

  test "the link to the plane prints its token as redacted, in its state and a link's message" do
    state = %Plane{url: "http://127.0.0.1:1", token: @plane_token, subject: "ada"}

    refute_secrets(printed(state))
    assert printed(state) =~ "token: :redacted"
    assert printed(state) =~ ~s(subject: "ada")
    assert printed(%Plane{}) =~ "token: nil"

    status =
      Plane.format_status(%{
        state: state,
        message: {:link, %{url: "http://127.0.0.1:1", token: @plane_token}}
      })

    refute_secrets(printed(status))
    assert status.message == {:link, [:token, :url]}
  end

  test "a connection prints no bearer, no loopback token and no buffered line" do
    state = %Connection{
      transport: {:tcp, nil},
      endpoint: %Endpoint{kind: :tcp, port: 4100, token: @loopback_token},
      bearer: @bearer,
      buffer: @buffered
    }

    refute_secrets(printed(state))
    assert printed(state) =~ "bearer: :redacted"
    assert printed(state) =~ "buffer: #{byte_size(@buffered)}"

    status =
      Connection.format_status(%{state: state, message: {:transport_data, @buffered}})

    refute_secrets(printed(status))
    assert status.message == {:transport_data, :redacted}
  end
end
