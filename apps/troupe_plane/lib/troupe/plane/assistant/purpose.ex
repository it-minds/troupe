defmodule Troupe.Plane.Assistant.Purpose do
  @moduledoc """
  One thing the plane asks its model for, and everything about it in one module: its
  name, the switch that turns it on (`assistant_<name>`, off, shown while `assistant` is
  on), what it tells the model, the schema the answer must hold to, and what it hands the
  model.

  The rule every purpose keeps: the plane hands a model what the plane already holds, a
  ledger figure, a profile's name, a run's webhook event, and never a session's words.
  `input/1` is where that is decided, so it is the function a reviewer reads first.
  """

  @doc "The purpose's name, the suffix of its switch and the `purpose` of its rows."
  @callback name() :: String.t()

  @doc "Its switch's label, summary and consequence, as the settings screen shows them."
  @callback label() :: String.t()
  @callback summary() :: String.t()
  @callback consequence() :: String.t()

  @doc "What the model is told to do, before the schema."
  @callback instructions() :: String.t()

  @doc "The JSON schema of the answer: an object, every property required."
  @callback schema() :: map()

  @doc "What the model is handed, built from the plane's own records and the caller's arguments."
  @callback input(map()) :: {:ok, map()} | {:error, term()}

  @doc "A purpose's switch: `assistant_<name>`."
  @spec setting(module()) :: String.t()
  def setting(purpose), do: "assistant_" <> purpose.name()
end
