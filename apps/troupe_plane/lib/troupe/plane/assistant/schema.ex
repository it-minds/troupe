defmodule Troupe.Plane.Assistant.Schema do
  @moduledoc """
  Whether an answer holds to its purpose's schema, whatever the provider did with
  `response_format`.

  The part of JSON Schema a purpose's schema uses and no more: `type` (object, array,
  string, integer, number, boolean), `properties`, `required`, `items`, `enum` and
  `additionalProperties: false`. A purpose that needs more says so here first.
  """

  @spec check(term(), map()) :: :ok | :error
  def check(value, schema) do
    if holds?(value, schema), do: :ok, else: :error
  end

  defp holds?(value, %{"enum" => values} = schema),
    do: value in values and holds?(value, Map.delete(schema, "enum"))

  defp holds?(value, %{"type" => "object"} = schema) when is_map(value) do
    properties = Map.get(schema, "properties", %{})

    Enum.all?(Map.get(schema, "required", []), &Map.has_key?(value, &1)) and
      Enum.all?(value, fn {key, item} ->
        case Map.fetch(properties, key) do
          {:ok, inner} -> holds?(item, inner)
          :error -> Map.get(schema, "additionalProperties", true) != false
        end
      end)
  end

  defp holds?(value, %{"type" => "array"} = schema) when is_list(value),
    do: Enum.all?(value, &holds?(&1, Map.get(schema, "items", %{})))

  defp holds?(value, %{"type" => "string"}), do: is_binary(value)
  defp holds?(value, %{"type" => "integer"}), do: is_integer(value)
  defp holds?(value, %{"type" => "number"}), do: is_number(value)
  defp holds?(value, %{"type" => "boolean"}), do: is_boolean(value)
  defp holds?(_value, %{"type" => _other}), do: false
  defp holds?(_value, _schema), do: true
end
