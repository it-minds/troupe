defmodule Troupe.Worker.CrashReportTest do
  @moduledoc """
  What a crash report of a session's manager and of the pod's link to the plane prints
  (#1539). The manager holds the session's context, data key and all, and the options the
  session was started with; the link holds the pod's enrolment token and whatever line is
  half-read into its buffer. Neither the key nor a token is printed, through
  `format_status/1` or inspected as the argument of a call that failed.
  """

  use ExUnit.Case, async: true

  alias Troupe.ObjectStore
  alias Troupe.Sessions.Context
  alias Troupe.Worker.Plane.Link
  alias Troupe.Worker.Session.Manager

  @data_key :binary.copy(<<0xD5, 0x1E, 0x07, 0xA3>>, 8)
  @store_secret "store-secret-4c1e9b"
  @kms_token "kms-token-3f81b0"
  @enrolment_token "enrolment-token-90a2ce"
  @buffered ~s({"id":7,"result":{"token":"buffered-token-e5c8d1")
  @secrets [
    @store_secret,
    @kms_token,
    @enrolment_token,
    "buffered-token-e5c8d1",
    "213, 30, 7, 163"
  ]

  defp printed(value), do: inspect(value, limit: :infinity, printable_limit: :infinity)

  defp refute_secrets(text) do
    for secret <- @secrets, do: refute(text =~ secret, "#{secret} was printed:\n#{text}")
  end

  defp context,
    do: %Context{
      session_id: "s-report",
      team: "dev",
      epoch: 2,
      data_key: @data_key,
      store: %ObjectStore{
        endpoint: "http://127.0.0.1:1",
        bucket: "sessions",
        access_key_id: "troupe",
        secret_access_key: @store_secret
      }
    }

  test "a manager's status prints no key, and names the options it was started with" do
    opts = [session_id: "s-report", context: context(), kms_options: [token: @kms_token]]
    state = %Manager{session_id: "s-report", context: context(), opts: opts}

    status = Manager.format_status(%{state: state, message: {:restart, opts}})

    refute_secrets(printed(status))
    assert status.state.context.data_key == :redacted
    assert status.state.opts == [:session_id, :context, :kms_options]
    assert status.message == {:restart, [:session_id, :context, :kms_options]}

    # A state printed as an argument, which no `format_status/1` reaches: the context's
    # own `Inspect` keeps the key out.
    assert printed(state) =~ "data_key: :redacted"
    refute printed(state) =~ "213, 30, 7, 163"
  end

  test "the link prints neither its token nor its buffer, inspected or through its status" do
    state = %Link{token: @enrolment_token, buffer: @buffered, host: "127.0.0.1", port: 1}

    refute_secrets(printed(state))
    assert printed(state) =~ "token: :redacted"
    assert printed(state) =~ "buffer: #{byte_size(@buffered)}"

    status = Link.format_status(%{state: state, message: {:tcp, nil, @buffered}})
    refute_secrets(printed(status))
    assert status.message == {:tcp, nil, :redacted}
  end
end
