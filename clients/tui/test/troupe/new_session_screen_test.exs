defmodule Troupe.NewSessionScreenTest do
  @moduledoc """
  `/new`'s prompt-first screen: the message box
  first, the settings as one sentence of chips, the line that says why the profile was
  picked, the inline tokens, the title from the first line, a full profile queued with the
  wait said on the curtain line until the plane places it, and "On this computer" greyed
  until the daemon link is up. The page is driven key by key; the queue goes through the
  TUI against `FakeRemote`. `Troupe.UI.NewSession` is held to the desktop app's examples.
  """

  use ExUnit.Case, async: false

  import Troupe.RemoteHelpers
  import Troupe.TestHelpers
  import Troupe.TUIHelpers

  alias ExRatatui.Event.Key
  alias Troupe.{Client, FakeRemote}
  alias Troupe.UI.{Lines, NewSession}
  alias Troupe.UI.TUI.NewSessionPage

  defp page(origin, opts) do
    NewSessionPage.open(
      Keyword.merge([origin: origin, workspace: tmp_workspace(), daemon_up: true], opts)
    )
  end

  defp keys(page, codes) do
    Enum.reduce(codes, page, fn code, page ->
      {:ok, page} = NewSessionPage.key(page, %Key{code: code, modifiers: []})
      page
    end)
  end

  defp typed(page, text), do: keys(page, String.graphemes(text))

  defp newline(page) do
    {:ok, page} = NewSessionPage.key(page, %Key{code: "j", modifiers: ["ctrl"]})
    page
  end

  defp plane do
    {remote, url} = start_remote!(transport: :http, profiles: FakeRemote.profile_fixtures())
    login!(remote, url)
    {:ok, origin} = Client.connect_plane(url)
    {remote, origin}
  end

  describe "the status lines" do
    test "the start screen's quip is one of the shared sentences, chosen by the page's seed" do
      one = page(nil, seed: "a")
      assert one.quip == Lines.first(:start_screen, "a")
      assert NewSessionPage.plain(one) =~ one.quip
      assert page(nil, seed: "a").quip == one.quip

      openings = for n <- 1..30, do: page(nil, seed: n).quip
      assert length(Enum.uniq(openings)) > 3
      assert Enum.all?(openings, &(&1 in Lines.all(:start_screen)))
    end

    test "the casting footer opens with a flourish and keeps its keys, in 80 columns" do
      for seed <- 1..40 do
        page = page(nil, seed: seed)
        waiting = footer(%{page | casting: %{waiting: true, failed: nil}})
        casting = footer(%{page | casting: %{waiting: false, failed: nil}})

        assert waiting =~ Lines.first(:waiting_for_a_place, seed)
        assert casting =~ Lines.first(:casting, seed)

        # A place frees only for a start the plane has queued; Esc leaves the start going.
        assert waiting =~ "Esc goes back; it starts when a place frees"
        assert casting =~ "Esc goes back to the form; the start goes on"
        refute casting =~ "place frees"

        for line <- [waiting, casting], do: assert(String.length(line) <= 80)
      end
    end

    test "a failed start has no flourish: the footer says what the keys do" do
      page = %{page(nil, seed: 1) | casting: %{waiting: false, failed: "no place"}}
      assert footer(page) == " casting — Enter or Esc back to the form "
    end

    defp footer(page), do: NewSessionPage.footer(page)
  end

  describe "the rules" do
    @names %{profiles: ["dev", "standard"], agents: ["build", "plan"]}

    test "are the desktop app's: tokens, what is left, the title, the pick and who" do
      assert NewSession.tokens("@dev fix it #plan /local", @names) == %{
               profile: "dev",
               agent: "plan",
               where: :local
             }

      assert NewSession.tokens("ask @someone about #123", @names) == %{}

      assert NewSession.clean("@dev  rewrite the loop #plan\nthen /local test it", @names) ==
               "rewrite the loop\nthen test it"

      assert NewSession.strip_kinds("fix it @dev #plan", [:profile], @names) == "fix it #plan"

      assert NewSession.title("Rewrite the placement loop. Corners first.") ==
               "Rewrite the placement loop"

      rows = [
        %{"name" => "dev", "capacity" => 6, "active_sessions" => 2},
        %{"name" => "standard", "capacity" => 6, "active_sessions" => 6}
      ]

      assert NewSession.auto_pick(rows, "standard") ==
               {"dev", "Picked dev: standard is full right now."}

      assert NewSession.auto_pick(rows, "dev") == {"dev", "Picked dev because you used it last."}

      assert NewSession.who(:platform, ["core", "salg"], false) ==
               "everyone on core and salg can open it"

      assert NewSession.who(:local, ["core"], false) == "only you can open it"

      assert %{full: false, at_ceiling: true} =
               NewSession.room(%{"capacity" => 4, "active_sessions" => 4, "max_sessions" => 4})
    end
  end

  describe "the screen" do
    test "picks the first profile with room, says why, and names it from the first line" do
      {_remote, origin} = plane()
      page = page(origin, where: :platform) |> typed("Ship the docs. Then tidy.")
      text = NewSessionPage.plain(page)

      assert text =~ "Runs [on the platform] with [code] as [build (default)]"
      assert text =~ "Picked code: the first profile with room right now."
      assert text =~ "CALLED Ship the docs"

      assert {:start, _page, ^origin,
              %{profile: "code", title: "Ship the docs", prompt: "Ship the docs. Then tidy."}} =
               NewSessionPage.key(page, %Key{code: "enter", modifiers: []})
    end

    test "shows the agent the profile offers as its default and leaves it to the plane, never build the profile lacks" do
      {_remote, origin} = plane()
      row = %{"name" => "dev", "capacity" => 4, "active_sessions" => 0, "agents" => ["pr-reviewer"]}
      page = %{page(origin, where: :platform) | profiles: [row]} |> typed("Review the diff")

      assert NewSessionPage.plain(page) =~ "with [dev] as [pr-reviewer (default)]"

      assert {:start, _page, ^origin, %{profile: "dev", agent: nil}} =
               NewSessionPage.key(page, %Key{code: "enter", modifiers: []})

      # One picked on the chip is sent, and said without "(default)".
      page = keys(page, ["tab", "right", "right", "enter"])
      assert [{"pr-reviewer", "pr-reviewer", "its default", true}] = NewSessionPage.options(page)
      page = keys(page, ["enter", "tab", "tab"])
      assert NewSessionPage.plain(page) =~ "with [dev] as [pr-reviewer]"

      assert {:start, _page, ^origin, %{profile: "dev", agent: "pr-reviewer"}} =
               NewSessionPage.key(page, %Key{code: "enter", modifiers: []})

      # Where the profile offers none, the create names none and the plane chooses.
      page = %{page | profiles: [%{row | "agents" => []}]}
      assert NewSessionPage.plain(page) =~ "with [dev] as [its default]"

      assert {:start, _page, ^origin, %{profile: "dev", agent: nil}} =
               NewSessionPage.key(page, %Key{code: "enter", modifiers: []})
    end

    test "calls a profile scaled to zero idle, not full, and starts on it rather than queueing" do
      {_remote, origin} = plane()
      row = %{"name" => "dev", "capacity" => 0, "active_sessions" => 0, "agents" => ["build"]}
      page = %{page(origin, where: :platform) | profiles: [row]} |> typed("wake up")
      text = NewSessionPage.plain(page)

      refute text =~ "full"
      refute text =~ "Full house"
      assert NewSessionPage.resolved(page).full == false
      assert NewSession.room(row).idle
      assert [{"dev", "dev", "idle", true}] = NewSessionPage.options(%{page | open: :profile})
      assert NewSession.auto_pick([row], "dev") == {"dev", "Picked dev because you used it last."}
    end

    test "reads the tokens, which win over a chip and leave the message; a chip picked takes its token out" do
      {_remote, origin} = plane()
      page = page(origin, where: :platform, profile: "code") |> typed("@docs #plan write it up")
      text = NewSessionPage.plain(page)
      assert text =~ "with [docs] as [plan]"
      assert text =~ "Set from your message: @docs #plan."

      # Tab to the chips, → to the profile, Enter opens its picker, Enter picks the first.
      page = keys(page, ["tab", "right", "enter"])
      assert NewSessionPage.plain(page) =~ "WHAT IT CAN REACH"
      page = keys(page, ["enter"])
      {text, _pos} = page.text
      assert text == "#plan write it up"
      assert NewSessionPage.plain(page) =~ "with [code] as [plan]"

      # In this box `/local` is a token and `@name` naming a profile is not a path.
      page = keys(page, ["tab", "tab"]) |> typed(" /local")
      assert NewSessionPage.plain(page) =~ "Runs [on this computer] in ["
      assert NewSessionPage.plain(page) =~ "· only you can open it"
    end

    test "greys On this computer, with why, until the daemon link is up" do
      page = page(nil, daemon_up: false)
      text = NewSessionPage.plain(page)
      assert text =~ "Runs [on this computer]"

      assert text =~
               "This computer's daemon isn't running. Start it with troupe daemon, and this switches on by itself."

      page = keys(page, ["tab", "enter"])

      assert [{:local, "On this computer", "DAEMON NOT RUNNING: " <> _, false}] =
               NewSessionPage.options(page)

      # Nothing starts while it is down.
      assert {:ok, %{casting: nil}} =
               NewSessionPage.key(keys(page, ["esc", "tab", "tab"]), %Key{
                 code: "enter",
                 modifiers: []
               })

      # The link comes up: it switches on by itself, with this computer's agents.
      page = NewSessionPage.daemon(page, true, ["build", "plan"])
      refute NewSessionPage.plain(page) =~ "isn't running"

      assert [{:local, "On this computer", _, true}] =
               NewSessionPage.options(%{page | open: :where})
    end

    test "the TUI switches the page on when the daemon link comes up" do
      {first, _, _ws} = start_session!(script: [{:text_and_tools, "hi", []}])
      {pid, _session} = start_tui(first)

      type(pid, "/new")
      press(pid, "enter")
      eventually(fn -> user_state(pid).focus == :new_session end)

      # As the page would have opened with the daemon down.
      :sys.replace_state(pid, fn s ->
        %{s | user_state: %{s.user_state | new_page: %{s.user_state.new_page | daemon_up: false}}}
      end)

      assert NewSessionPage.plain(user_state(pid).new_page) =~ "isn't running"
      send(pid, {:troupe_daemon_link, true})
      eventually(fn -> user_state(pid).new_page.daemon_up end)
      refute NewSessionPage.plain(user_state(pid).new_page) =~ "isn't running"
    end

    test "a platform start from the TUI does not carry the agent on screen: the profile's default is the plane's" do
      profiles =
        Enum.map(FakeRemote.profile_fixtures(), fn
          %{"name" => "code"} = row ->
            %{row | "agents" => [%{"name" => "pr-reviewer", "mode" => "primary"}]}

          row ->
            row
        end)

      {remote, url} = start_remote!(transport: :http, profiles: profiles)
      login!(remote, url)
      {first, _, _ws} = start_session!(script: [{:text_and_tools, "hi", []}])
      {pid, _session} = start_tui(first)
      assert user_state(pid).default_agent == "build"

      type(pid, "/new --remote code")
      press(pid, "enter")
      eventually(fn -> user_state(pid).focus == :new_session end)

      assert NewSessionPage.plain(user_state(pid).new_page) =~
               "with [code] as [pr-reviewer (default)]"

      type(pid, "review the diff")
      press(pid, "enter")

      params =
        eventually(fn ->
          Enum.find_value(FakeRemote.calls(remote), fn
            {"session.create", params} -> params
            _ -> nil
          end)
        end)

      assert params["profile"] == "code"
      assert params["agent"] == nil
    end

    # troupe #1595: `/upload <path>` lines in the box hand files to the session first.
    test "lists the files /upload lines name under the box, takes them out of the instruction, and starts without a prompt" do
      {_remote, origin} = plane()
      ws = tmp_workspace(%{"logo.png" => <<0xFF, 0xFE, 0x00>>, "notes.md" => "# Notes\n"})
      logo = Path.join(ws, "logo.png")
      notes = Path.join(ws, "notes.md")

      page =
        page(origin, where: :platform)
        |> typed("Describe the logo")
        |> newline()
        |> typed("/upload #{logo}")
        |> newline()
        |> typed("/upload #{notes}")

      text = NewSessionPage.plain(page)
      assert text =~ "▤ #{logo}  3 bytes"
      assert text =~ "▤ #{notes}  8 bytes"
      assert text =~ "CALLED Describe the logo"

      assert {:start, _page, ^origin, params} =
               NewSessionPage.key(page, %Key{code: "enter", modifiers: []})

      assert params.prompt == nil
      assert params.instruction == "Describe the logo"
      assert params.uploads == [logo, notes]

      # A file that cannot be read is said under the box and blocks the start.
      missing = Path.join(ws, "gone.zip")
      page = page(origin, where: :platform) |> typed("/upload #{missing}")
      assert NewSessionPage.plain(page) =~ "#{missing}  no such file or directory"
      assert NewSessionPage.resolved(page).blocked
      assert {:ok, _page} = NewSessionPage.key(page, %Key{code: "enter", modifiers: []})

      # Without files the create carries the prompt as before.
      assert {:start, _page, ^origin, %{prompt: "plain words"}} =
               page(origin, where: :platform)
               |> typed("plain words")
               |> NewSessionPage.key(%Key{code: "enter", modifiers: []})
    end

    test "a start with a file creates without a prompt, uploads the file, then sends the instruction with the line" do
      # The fake names `fs_upload_bytes`, as a pod does: the file is not text (#1598).
      {remote, url} =
        start_remote!(
          transport: :http,
          profiles: FakeRemote.profile_fixtures(),
          capabilities: %{"fs_upload_bytes" => true}
        )

      login!(remote, url)
      {first, _, _ws} = start_session!(script: [{:text_and_tools, "hi", []}])
      {pid, _session} = start_tui(first)
      ws = tmp_workspace(%{"logo.png" => <<0xFF, 0xFE, 0x00>>})
      logo = Path.join(ws, "logo.png")

      type(pid, "/new --remote code")
      press(pid, "enter")
      eventually(fn -> user_state(pid).focus == :new_session end)

      type(pid, "Describe the logo")
      press(pid, "j", ["ctrl"])
      type(pid, "/upload #{logo}")
      press(pid, "enter")

      eventually(fn -> user_state(pid).focus == :command end, 10_000)

      sent =
        eventually(fn ->
          Enum.find_value(FakeRemote.calls(remote), fn
            {"input.send", params} -> params["text"]
            _ -> nil
          end)
        end)

      methods = remote |> FakeRemote.calls() |> Enum.map(&elem(&1, 0))

      # What went wrong is on the curtain line, in the server's words, and in what the
      # fake was asked: both said here, since the line alone says only that it did not go.
      assert sent == "Describe the logo\n\nuploaded #{logo} (3 bytes) to session:/logo.png",
             "notices: #{inspect(user_state(pid).model.notices)}; calls: #{inspect(methods)}; " <>
               "worker: #{inspect(Troupe.Remote.Worker.status(user_state(pid).session_id))}"

      create = Enum.find_index(methods, &(&1 == "session.create"))
      upload = Enum.find_index(methods, &(&1 == "fs.upload"))
      input = Enum.find_index(methods, &(&1 == "input.send"))
      assert create < upload and upload < input

      {"session.create", created} =
        Enum.find(FakeRemote.calls(remote), &match?({"session.create", _}, &1))

      assert created["prompt"] in [nil, ""]
      assert created["title"] == "Describe the logo"

      {"fs.upload", uploaded} = Enum.find(FakeRemote.calls(remote), &match?({"fs.upload", _}, &1))
      assert uploaded["path"] == "session:/logo.png"
      assert uploaded["bytes"] == Base.encode64(<<0xFF, 0xFE, 0x00>>)
    end

    test "with no plane, a --remote profile is said dropped, with what to do" do
      page = page(nil, where: :platform, profile: "dev", plane_why: :logged_out)
      text = NewSessionPage.plain(page)
      assert text =~ "Runs [on this computer]"

      assert text =~
               "This computer is not signed in to a platform, so dev is not on offer: run troupe login <plane-url>. Enter starts it on this computer."

      text =
        NewSessionPage.plain(page(nil, where: :platform, profile: "dev", plane_why: :local_only))

      assert text =~ "Local only is on, so the platform is not asked and dev is not on offer."
    end

    test "a profile the person may not use is said, and nothing starts" do
      {_remote, origin} = plane()
      page = page(origin, where: :platform, profile: "nope") |> typed("try it")
      text = NewSessionPage.plain(page)
      assert text =~ "with [nope]"
      assert text =~ "You may not start a session on nope. The profile chip lists the ones you may."
      assert {:ok, %{casting: nil}} = NewSessionPage.key(page, %Key{code: "enter", modifiers: []})
    end

    test "a plane error is said as the plane's error, not as having no profile" do
      # Over the socket, where the fake answers an injected failure.
      {remote, url} = start_remote!(profiles: FakeRemote.profile_fixtures())
      login!(remote, url)
      {:ok, origin} = Client.connect_plane(url)
      :ok = FakeRemote.fail_next(remote, "profiles.list", -32_603, "the database is down")
      text = NewSessionPage.plain(page(origin, where: :platform))
      refute text =~ "There is no profile you may start a session on."
      assert text =~ "The platform did not list your profiles: "
      assert text =~ "the database is down"

      assert NewSession.plane_error("signed out: token expired") ==
               "Your sign-in to the platform has run out: run troupe login <plane-url>, then /new again."

      assert NewSession.plane_error(:logged_out) =~ "run troupe login <plane-url>"
    end

    test "the agent chip with nothing to pick says why instead of opening an empty picker" do
      {_remote, origin} = plane()
      row = %{"name" => "dev", "capacity" => 4, "active_sessions" => 0, "agents" => []}
      page = %{page(origin, where: :platform) | profiles: [row]}

      page = keys(page, ["tab", "right", "right", "enter"])
      assert page.open == nil
      assert NewSessionPage.plain(page) =~ "dev offers no agents to pick."
      refute NewSessionPage.plain(page) =~ "HOW IT STARTS"
      # The next key takes the line away.
      refute NewSessionPage.plain(keys(page, ["left"])) =~ "offers no agents"

      page = page(nil, daemon_up: false) |> keys(["tab", "right", "right", "enter"])
      assert page.open == nil

      assert NewSessionPage.plain(page) =~
               "This computer's daemon is not running, so there is no agent to pick. Start it with troupe daemon."
    end

    test "the private pre-set is this computer's: on the platform the session is the team's" do
      {_remote, origin} = plane()
      text = NewSessionPage.plain(page(origin, where: :platform, private: true))
      refute text =~ "only you can open it"
      assert text =~ "can open it"
      assert NewSessionPage.plain(page(nil, private: true)) =~ "only you can open it"
    end

    test "a full profile is queued, the wait said on the curtain line, and the session opens once placed" do
      {remote, url} = start_remote!(transport: :http, profiles: FakeRemote.profile_fixtures())
      login!(remote, url)
      :ok = FakeRemote.room(remote, "code", %{"free" => 0, "total" => 8})
      {first, _, _ws} = start_session!(script: [{:text_and_tools, "hi", []}])
      {pid, session} = start_tui(first)

      type(pid, "/new --remote code")
      press(pid, "enter")
      eventually(fn -> user_state(pid).focus == :new_session end)

      assert NewSessionPage.plain(user_state(pid).new_page) =~
               "Full house: code has 8 of 8 running."

      type(pid, "wait your turn")
      press(pid, "enter")

      eventually(fn -> screen_text(pid, session) =~ "waiting for a free place in code" end)

      assert NewSessionPage.plain(user_state(pid).new_page) =~
               "waiting Waiting for a free place in code"

      pending =
        eventually(fn ->
          Enum.find_value(FakeRemote.calls(remote), fn
            {"token.mint", %{"session_id" => sid}} -> sid
            _ -> nil
          end)
        end)

      :ok = FakeRemote.place(remote, pending)
      eventually(fn -> user_state(pid).session_id == pending end, 10_000)
      assert user_state(pid).focus == :command
    end
  end
end
