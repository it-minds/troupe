defmodule Troupe.Proposals do
  @moduledoc """
  Where a session's proposals are checked and a `never` is kept (#1208): the host's.

  The harness proposes something to a session's owner (`Troupe.Session.Proposals`) only
  where the host installed somewhere to ask first, because whether it may is not the
  core's to know: a pod asks the plane over its control link, which reads the session's
  team, its owner and what they said before, and answers whether to propose and how a yes
  would be carried out. A host that installs nothing, as a person's machine does, has no
  scheduler to offer, and no proposal is made there, nor is `propose_rerun` offered.

  Installed together:

    * `check`, given the session id and the proposal (`kind`, `key`, `draft`), answers
      `{:ok, %{"propose" => true, "mode" => ..., "draft" => ...}}` with what the plane
      adds to the draft, or `{:ok, %{"propose" => false, "reason" => ...}}`, or an error;
    * `never`, given the session id, the proposal's `kind` and `key`, keeps the owner's
      "never for this" where the next session of theirs is checked against it;
    * `record:`, optional, given the session id and what happened (`event` `made` with
      `id`, `kind`, `key`, `mode` and `by`, `rule` or `request`; or `answered` with
      `decision` `later` or `never`), keeps it where an administrator reads whether a
      session was asked and what was answered.

  Installing them gives the host's sessions the tool `propose_rerun`
  (`Troupe.Tools.ProposeRerun`), through which the person asks for a proposal.
  """

  @typedoc "What the host answers about one proposal."
  @type answer :: %{String.t() => term()}

  @type check :: (String.t(), map() -> {:ok, answer()} | {:error, term()})
  @type never :: (String.t(), String.t(), String.t() -> :ok | {:error, term()})
  @type recorder :: (String.t(), map() -> :ok | {:error, term()})

  @doc "Install the host's functions, and offer its sessions `propose_rerun`."
  @spec install(check(), never(), keyword()) :: :ok
  def install(check, never, opts \\ []) when is_function(check, 2) and is_function(never, 3) do
    record = Keyword.get(opts, :record)
    Application.put_env(:troupe_core, :proposals, %{check: check, never: never, record: record})
    tools = Application.get_env(:troupe_core, :extra_tools, [])

    unless Troupe.Tools.ProposeRerun in tools,
      do: Application.put_env(:troupe_core, :extra_tools, tools ++ [Troupe.Tools.ProposeRerun])

    :ok
  end

  @doc "Take them away again, as a test that installed them does."
  @spec uninstall() :: :ok
  def uninstall do
    Application.delete_env(:troupe_core, :proposals)

    Application.put_env(
      :troupe_core,
      :extra_tools,
      List.delete(Application.get_env(:troupe_core, :extra_tools, []), Troupe.Tools.ProposeRerun)
    )
  end

  @doc "Whether this host installed anywhere to ask: whether proposals are made here at all."
  @spec proposes?() :: boolean()
  def proposes?, do: match?(%{check: _, never: _}, Application.get_env(:troupe_core, :proposals))

  @doc "Ask the host whether to make `proposal` in `session_id`, and how."
  @spec check(String.t(), map()) :: {:ok, answer()} | {:error, term()}
  def check(session_id, proposal) do
    case Application.get_env(:troupe_core, :proposals) do
      %{check: check} -> check.(session_id, proposal)
      _none -> {:ok, %{"propose" => false, "reason" => "nothing here schedules"}}
    end
  end

  @doc "Keep the owner's never for `kind` and `key`, asked from `session_id`."
  @spec never(String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def never(session_id, kind, key) do
    case Application.get_env(:troupe_core, :proposals) do
      %{never: never} -> never.(session_id, kind, key)
      _none -> {:error, "nothing here keeps it"}
    end
  end

  @doc "Tell the host what happened to a proposal of `session_id`; `:ok` where it keeps nothing."
  @spec record(String.t(), map()) :: :ok | {:error, term()}
  def record(session_id, data) do
    case Application.get_env(:troupe_core, :proposals) do
      %{record: record} when is_function(record, 2) -> record.(session_id, data)
      _none -> :ok
    end
  end
end
