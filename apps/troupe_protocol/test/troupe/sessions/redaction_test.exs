defmodule Troupe.Sessions.RedactionTest do
  @moduledoc """
  What a crash report of a session's sealer prints (#1539). The sealer holds the session's
  context, and the context holds the data key that opens every event the session stored;
  a store with a credential holds its secret, and a daemon's endpoint the token a caller on
  loopback signs in with. None of them is printed, wherever the value sits: inspected on
  its own, as a process's state, or as the argument of a call that failed.
  """

  # Not async: the logger's level is the whole VM's, and a report prints a state at `debug`.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Troupe.ObjectStore
  alias Troupe.Protocol.Endpoint
  alias Troupe.Sessions.{Context, Sealer}

  # One key that prints as text and one that prints as bytes, so neither way of printing a
  # binary hides a leak from the search.
  @text_key String.duplicate("KEYBYTES", 4)
  @byte_key :binary.copy(<<0xD5, 0x1E, 0x07, 0xA3>>, 8)
  @store_secret "store-secret-4c1e9b"
  @endpoint_token "endpoint-token-82d0f6"

  defp store,
    do: %ObjectStore{
      endpoint: "http://127.0.0.1:1",
      bucket: "sessions",
      access_key_id: "troupe",
      secret_access_key: @store_secret
    }

  defp context(key),
    do: %Context{session_id: "s-redaction", team: "dev", epoch: 3, data_key: key, store: store()}

  defp printed(value), do: inspect(value, limit: :infinity, printable_limit: :infinity)

  defp refute_secrets(text) do
    secrets = [@text_key, @store_secret, @endpoint_token, printed(@byte_key), "213, 30, 7, 163"]
    for secret <- secrets, do: refute(text =~ secret, "#{secret} was printed:\n#{text}")
  end

  test "a context prints its key and its store's secret as redacted and the rest as it is" do
    for key <- [@text_key, @byte_key] do
      text = printed(context(key))

      refute_secrets(text)
      assert text =~ "%Troupe.Sessions.Context{"
      assert text =~ "data_key: :redacted"
      assert text =~ ~s(session_id: "s-redaction")
      assert text =~ "epoch: 3"
      assert text =~ ~s(access_key_id: "troupe")
      assert text =~ "secret_access_key: :redacted"
    end

    # For printing only: the context still seals with its key.
    assert context(@byte_key).data_key == @byte_key
  end

  test "a store and an endpoint print no credential, and say whether there was one" do
    refute_secrets(printed(store()))
    assert printed(store()) =~ ~s(bucket: "sessions")

    endpoint = %Endpoint{kind: :tcp, port: 4100, token: @endpoint_token}
    refute_secrets(printed(endpoint))
    assert printed(endpoint) =~ "token: :redacted"
    assert printed(%Endpoint{kind: :unix, path: "/run/troupe.sock"}) =~ "token: nil"
  end

  test "a sealer's status, state and re-key message print no key" do
    state = %Sealer{context: context(@byte_key)}

    status =
      Sealer.format_status(%{state: state, message: {:rekey, @text_key, 2}, reason: :boom})

    refute_secrets(printed(status))
    assert status.message == {:rekey, :redacted, 2}
    assert status.state.context.data_key == :redacted
    assert status.reason == :boom
  end

  # A request the sealer has no clause for ends it as a crash does: the report prints its
  # state, and its stacktrace the state again as the argument of the call that failed.
  test "a sealer that crashes logs a report that holds no key" do
    Process.flag(:trap_exit, true)
    {:ok, pid} = Sealer.start_link(context: context(@byte_key), seal_interval_ms: 600_000)
    ref = Process.monitor(pid)
    level = Logger.level()

    log =
      try do
        Logger.configure(level: :debug)

        capture_log(fn ->
          catch_exit(GenServer.call(pid, :not_a_request))
          assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
        end)
      after
        Logger.configure(level: level)
      end

    assert log =~ "terminating"
    assert log =~ "FunctionClauseError"
    assert log =~ "%Troupe.Sessions.Sealer{"
    assert log =~ "data_key: :redacted"
    refute_secrets(log)
  end
end
