defmodule Troupe.Agent.FailedCallTest do
  @moduledoc """
  A model call that fails or times out says what a gateway's operator can look it up by:
  the name it was sent with, the gateway's request id where the answer's headers came,
  which limit ended it and how far its answer got. Over a real connection, since what
  arrives before the body is the transport's to tell.
  """

  # Not async: its log tests let the agent's `info` lines through, a level for the whole VM
  # that another module's tests set and clear as well, and async ones would clear it under it.
  use Troupe.SessionCase, async: false

  import ExUnit.CaptureLog

  alias Troupe.Agent.Server
  alias Troupe.Test.StallStandIn

  # The first request a test VM makes loads the HTTP client's modules, which from a slow
  # disk takes longer than the limits these calls are given: done once here instead.
  defp warm(stand_in),
    do: {:ok, %Req.Response{status: 404}} = Req.get(stand_in.base_url <> "/warm", retry: false)

  defp stand_in(answer, headers \\ []) do
    stand_in = StallStandIn.start(answer: answer, headers: headers)
    on_exit(fn -> StallStandIn.stop(stand_in) end)
    warm(stand_in)
    stand_in
  end

  defp run(context, stand_in, overrides) do
    %{session: session} =
      start_session(context,
        config_overrides:
          [
            provider: "openai",
            model: "gpt-test",
            base_url: stand_in.base_url,
            api_key: "test-key"
          ] ++
            overrides
      )

    :ok = Troupe.subscribe(session.id)
    Troupe.send_input(session.id, "go")
    session.id
  end

  test "an answer that sent its headers and then nothing carries the gateway's id", context do
    stand_in = stand_in(:headers, [{"x-litellm-call-id", "gw-call-1"}])
    sid = run(context, stand_in, llm_first_byte_ms: 500, llm_timeout_ms: 1_500)

    assert_receive {:stall_stand_in, :request, sent}, 5_000
    request = await_event(sid, :llm_request, 5_000)
    error = await_event(sid, :llm_error, 10_000)

    # The headers met the first-byte limit: the whole call's ended it.
    assert error.data["reason"] =~ "did not answer in time"
    assert error.data["limit"] == "total"
    assert error.data["received"] == "headers"
    assert error.data["gateway"] == %{"request_id" => "gw-call-1"}

    assert error.data["request_id"] == request.data["request_id"]
    assert sent["x-request-id"] == request.data["request_id"]
    refute Map.has_key?(error.data, "bytes")
  end

  test "a call nothing came back from carries the name it was sent with", context do
    stand_in = stand_in(:silent)
    sid = run(context, stand_in, llm_first_byte_ms: 500, llm_timeout_ms: 5_000)

    assert_receive {:stall_stand_in, :request, sent}, 5_000
    request = await_event(sid, :llm_request, 5_000)
    error = await_event(sid, :llm_error, 10_000)

    assert error.data["limit"] == "first_byte"
    assert error.data["received"] == "none"
    refute Map.has_key?(error.data, "gateway")

    id = request.data["request_id"]
    assert id =~ ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/
    assert sent["x-request-id"] == id
    assert error.data["request_id"] == id
  end

  test "an error status carries the gateway's id, and no limit", context do
    stand_in = stand_in({:status, 404}, [{"x-litellm-call-id", "gw-call-404"}])
    sid = run(context, stand_in, [])

    assert_receive {:stall_stand_in, :request, sent}, 5_000
    request = await_event(sid, :llm_request, 5_000)
    error = await_event(sid, :llm_error, 10_000)

    assert error.data["reason"] =~ "does not know that model"
    assert error.data["gateway"] == %{"request_id" => "gw-call-404"}
    assert error.data["request_id"] == request.data["request_id"]
    assert sent["x-request-id"] == request.data["request_id"]
    refute Map.has_key?(error.data, "limit")

    # The error's body is what arrived: its size and its times, nothing of what it said
    # but the sentence's words.
    assert %{"received" => "body", "bytes" => bytes, "seconds" => seconds, "last_byte_at" => at} =
             error.data

    assert bytes > 0 and is_float(seconds)
    assert {:ok, _at, 0} = DateTime.from_iso8601(at)
  end

  describe "the log line of the failed call" do
    setup do
      # The suite logs nothing below `critical`; the agent's lines are at `info`, the
      # daemon's and the worker's level, and are let through for this module alone.
      Logger.put_module_level(Server, :info)
      on_exit(fn -> Logger.delete_module_level(Server) end)
      :ok
    end

    test "names the gateway's id where the headers gave one", context do
      stand_in = stand_in(:headers, [{"x-litellm-call-id", "gw-call-2"}])

      log =
        capture_log(fn ->
          sid = run(context, stand_in, llm_first_byte_ms: 500, llm_timeout_ms: 1_000)
          await_event(sid, :turn_ended, 10_000)
          send(self(), {:sid, sid})
        end)

      assert_received {:sid, sid}

      assert failed_line(log, sid) =~
               ~r/root turn 1 failed after \d+ ms: the model did not answer in time; gateway request id gw-call-2$/
    end

    test "names the call's own where nothing came", context do
      stand_in = stand_in(:silent)

      log =
        capture_log(fn ->
          sid = run(context, stand_in, llm_first_byte_ms: 300, llm_timeout_ms: 5_000)
          request = await_event(sid, :llm_request, 5_000)
          await_event(sid, :turn_ended, 10_000)
          send(self(), {:sid, sid, request.data["request_id"]})
        end)

      assert_received {:sid, sid, id}
      assert String.ends_with?(failed_line(log, sid), "; our request id " <> id)
    end
  end

  # Other tests' sessions log into the same capture; only this one's line counts.
  defp failed_line(log, sid) do
    log
    |> String.split("\n")
    |> Enum.find(
      "",
      &(String.contains?(&1, "troupe: #{sid} ") and String.contains?(&1, " failed after "))
    )
    |> String.trim_trailing()
  end

  test "every call goes with a name of its own", context do
    stand_in = stand_in({:status, 404})
    sid = run(context, stand_in, [])

    assert_receive {:stall_stand_in, :request, first}, 5_000
    await_event(sid, :turn_ended, 10_000)
    Troupe.send_input(sid, "again")
    assert_receive {:stall_stand_in, :request, second}, 5_000

    assert is_binary(first["x-request-id"]) and is_binary(second["x-request-id"])
    assert first["x-request-id"] != second["x-request-id"]
  end
end
