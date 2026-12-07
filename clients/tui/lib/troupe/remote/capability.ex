defmodule Troupe.Remote.Capability do
  @moduledoc """
  What a remote session lets you do right now, and why not when it does not.

  One function, used in two places that must agree: the worker publishes it as
  a `:remote_status` event so the view can grey a control out without asking
  anything at render time, and `Troupe.Client.capability/1` answers with it when
  a caller asks directly.
  """

  alias Troupe.Client.NotWoken

  # `relayed?` is a laptop's session reached through the plane, which answers an approval
  # once; the worker adds it from the laptop's `initialize`.
  @type t :: %{
          required(:state) => atom(),
          required(:scopes) => [String.t()],
          required(:can_input?) => boolean(),
          required(:can_approve?) => boolean(),
          required(:reason) => String.t() | nil,
          required(:up?) => boolean(),
          required(:remote?) => boolean(),
          optional(:relayed?) => boolean()
        }

  @doc """
  The capability of a session in `state`, with `scopes`, on a connection that is `up?`.
  `error` is the connection's last one: `{:lost, why}` once it has stopped trying.
  `not_woken` is what the plane said its pods could not wake it with (`activation_error`),
  which a session waiting for its next try, or parked read-only for it, says instead.
  """
  @spec of(atom(), [String.t()], boolean(), term(), map() | nil) :: t()
  def of(state, scopes, up?, error \\ nil, not_woken \\ nil) do
    {can?, reason} =
      cond do
        state == :read_only and is_map(not_woken) ->
          {false, NotWoken.line(not_woken, true)}

        state == :read_only ->
          {false, "this session is read-only"}

        state == :erasure_pending ->
          {false, "this session is waiting to be erased"}

        state == :erased ->
          {false, "this session has been erased"}

        state == :pending and is_map(not_woken) ->
          {false, NotWoken.line(not_woken, false) <> " /retry tries it now."}

        state == :pending ->
          {false, "waiting for a free place; it wakes by itself when one frees"}

        match?({:lost, _why}, error) ->
          {false, "lost the session: #{elem(error, 1)}"}

        not up? ->
          {false, "reconnecting to the worker"}

        "control" not in scopes ->
          {false, "your token only has the observe scope"}

        true ->
          {true, nil}
      end

    %{
      state: state,
      scopes: scopes,
      can_input?: can?,
      can_approve?: can?,
      reason: reason,
      up?: up?,
      remote?: true
    }
  end
end
