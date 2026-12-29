defmodule Troupe.Plane.Gitops.SkillSources do
  @moduledoc """
  A `ConfigBundle`'s skills that name a ConfigMap in place of their files.

  A skill may say `from: {configMap: <name>, items: [{key, path}]}`. The pass reads that
  ConfigMap in the plane's namespace and puts its `data` in as the skill's `files` and its
  `binaryData` as the skill's `assets`, still base64, with
  `description` and `agents` from `SKILL.md`'s frontmatter where the entry does not say
  them. What comes out is an ordinary bundle document: it is checked, hashed and published
  like any other, and nothing after this knows a ConfigMap was ever read. `items` gives a key
  a path, in either of the two, since a ConfigMap's key cannot hold a slash; without it every
  key is a file under its own name.

  A ConfigMap is read once per name in one resource, and nothing is read for a resource with
  no `from`.
  """

  alias Troupe.Plane.Provision
  alias Troupe.Protocol.AgentDefinition

  @typedoc "What a version was resolved from, one for each ConfigMap read, by name."
  @type source :: %{String.t() => String.t() | nil}

  # A ConfigMap's name is a DNS subdomain: at most this long.
  @max_name 253

  @doc """
  The spec with every skill's `from` resolved, and the ConfigMaps read to do it, or every
  reason a skill cannot be resolved, as sentences. A spec with no `from` comes back as it
  is.
  """
  @spec resolve(map(), (String.t() -> {:ok, map()} | {:error, term()})) ::
          {:ok, map(), [source()]} | {:error, [String.t()]}
  def resolve(spec, get \\ &fetch/1)

  def resolve(%{"skills" => skills} = spec, get) when is_list(skills) do
    if Enum.any?(skills, &referenced?/1), do: referred(spec, skills, get), else: {:ok, spec, []}
  end

  def resolve(spec, _get), do: {:ok, spec, []}

  # Every skill is resolved, so that all of a resource's refusals are said at once.
  defp referred(spec, skills, get) do
    {resolved, {errors, read}} = Enum.map_reduce(skills, {[], %{}}, &entry(&1, &2, get))

    case errors do
      [] -> {:ok, Map.put(spec, "skills", resolved), sources(read)}
      errors -> {:error, Enum.reverse(errors)}
    end
  end

  defp entry(skill, {errors, read}, get) do
    case skill(skill, get, read) do
      {:ok, entry, read} -> {entry, {errors, read}}
      {:error, message, read} -> {skill, {[message | errors], read}}
    end
  end

  # A skill that names one. Anything else is the bundle's own check's to say.
  defp referenced?(%{"from" => _}), do: true
  defp referenced?(_skill), do: false

  defp sources(read) do
    for {name, {:ok, map}} <- Enum.sort(read) do
      %{"name" => name, "resource_version" => get_in(map, ["metadata", "resourceVersion"])}
    end
  end

  defp skill(%{"from" => from} = entry, get, read) do
    case reference(entry, from) do
      {:ok, name, map_name, items} ->
        {answer, read} = read_once(map_name, get, read)

        case taken(name, map_name, items, answer) do
          {:ok, files, assets} -> {:ok, resolved(entry, files, assets), read}
          {:error, message} -> {:error, message, read}
        end

      {:error, message} ->
        {:error, message, read}
    end
  end

  defp skill(entry, _get, read), do: {:ok, entry, read}

  defp read_once(map_name, get, read) do
    case Map.fetch(read, map_name) do
      {:ok, answer} ->
        {answer, read}

      :error ->
        answer = get.(map_name)
        {answer, Map.put(read, map_name, answer)}
    end
  end

  # -- the reference ------------------------------------------------------------

  defp reference(%{"name" => name} = entry, from) when is_binary(name) do
    cond do
      Map.has_key?(entry, "files") ->
        {:error, "skill #{name} has both from and files: say one"}

      Map.has_key?(entry, "assets") ->
        {:error, "skill #{name} has both from and assets: say one"}

      not is_map(from) ->
        {:error, shape(name)}

      true ->
        in_reference(name, from)
    end
  end

  defp reference(_entry, _from), do: {:error, "a skill with from needs a name"}

  defp in_reference(name, from) do
    case Enum.sort(Map.keys(from) -- ["configMap", "items"]) do
      [] ->
        with {:ok, map_name} <- map_name(name, from["configMap"]),
             {:ok, items} <- items(name, from) do
          {:ok, name, map_name, items}
        end

      others ->
        {:error, "skill #{name}: from takes configMap and items, not #{Enum.join(others, ", ")}"}
    end
  end

  defp shape(name), do: "skill #{name}: from names a ConfigMap, as {configMap: <name>}"

  defp map_name(name, nil), do: {:error, shape(name)}

  defp map_name(name, value) do
    if config_map_name?(value),
      do: {:ok, value},
      else: {:error, "skill #{name}: from.configMap #{inspect(value)} is not a ConfigMap's name"}
  end

  defp config_map_name?(value) when is_binary(value) do
    value != "" and byte_size(value) <= @max_name and
      value |> :binary.bin_to_list() |> Enum.all?(&name_byte?/1) and
      alphanumeric?(:binary.first(value)) and alphanumeric?(:binary.last(value))
  end

  defp config_map_name?(_value), do: false

  defp name_byte?(byte), do: alphanumeric?(byte) or byte in [?-, ?.]
  defp alphanumeric?(byte), do: byte in ?a..?z or byte in ?0..?9

  # `nil` where the reference takes every key under its own name.
  defp items(name, from) do
    case Map.fetch(from, "items") do
      :error ->
        {:ok, nil}

      {:ok, [_ | _] = items} ->
        if Enum.all?(items, &item?/1),
          do: distinct(name, items),
          else: {:error, items_shape(name)}

      {:ok, _other} ->
        {:error, items_shape(name)}
    end
  end

  defp item?(%{"key" => key, "path" => path} = item),
    do: is_binary(key) and is_binary(path) and map_size(item) == 2

  defp item?(_item), do: false

  defp items_shape(name), do: "skill #{name}: from.items is a list of {key, path}"

  defp distinct(name, items) do
    paths = Enum.map(items, & &1["path"])

    case paths -- Enum.uniq(paths) do
      [] -> {:ok, items}
      [path | _] -> {:error, "skill #{name}: from.items gives #{path} twice"}
    end
  end

  # -- what was read --------------------------------------------------------------

  defp taken(skill, map_name, _items, {:error, :not_found}),
    do:
      {:error,
       "skill #{skill}: ConfigMap #{map_name} is not in the plane's namespace " <>
         Provision.namespace()}

  defp taken(skill, map_name, _items, {:error, :forbidden}),
    do:
      {:error,
       "skill #{skill}: the plane may not read ConfigMap #{map_name}: apply this release's " <>
         "chart, whose Role lets it"}

  defp taken(skill, map_name, _items, {:error, reason}),
    do:
      {:error,
       "skill #{skill}: ConfigMap #{map_name} could not be read (#{said(reason)}); the next " <>
         "pass tries again"}

  defp taken(skill, map_name, items, {:ok, map}) do
    {data, binary} = {keys_of(map, "data"), keys_of(map, "binaryData")}

    if map_size(data) == 0 and map_size(binary) == 0,
      do: {:error, "skill #{skill}: ConfigMap #{map_name} has no data"},
      else: files(skill, map_name, items, data, binary)
  end

  defp keys_of(map, field) do
    case map[field] do
      %{} = keys -> keys
      _none -> %{}
    end
  end

  defp files(_skill, _map_name, nil, data, binary), do: {:ok, data, binary}

  defp files(skill, map_name, items, data, binary) do
    case Enum.find(items, &(not (Map.has_key?(data, &1["key"]) or Map.has_key?(binary, &1["key"])))) do
      nil -> {:ok, picked(items, data), picked(items, binary)}
      %{"key" => key} -> {:error, "skill #{skill}: ConfigMap #{map_name} has no key #{key}"}
    end
  end

  # The items whose key is in `from`, under the path each gives it.
  defp picked(items, from),
    do: for(%{"key" => key, "path" => path} <- items, Map.has_key?(from, key), into: %{}, do: {path, from[key]})

  defp said(%K8s.Client.APIError{reason: reason}), do: reason
  defp said({:exit, _reason}), do: "the cluster did not answer"
  defp said(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp said(%{__exception__: true} = error), do: Exception.message(error)
  defp said(reason), do: inspect(reason)

  # -- the frontmatter ------------------------------------------------------------

  defp resolved(entry, files, assets) do
    said = frontmatter(files["SKILL.md"])

    entry
    |> Map.delete("from")
    |> Map.put("files", files)
    |> then(&if(assets == %{}, do: &1, else: Map.put(&1, "assets", assets)))
    |> fill("description", said["description"], &is_binary/1)
    # A malformed `agents` is passed on as it is, for the bundle's check to refuse.
    |> fill("agents", said["agents"], fn _ -> true end)
  end

  defp fill(entry, key, value, usable?) do
    if is_nil(entry[key]) and not is_nil(value) and usable?.(value),
      do: Map.put(entry, key, value),
      else: entry
  end

  # Unreadable frontmatter fills nothing in; the manifest's own check refuses it.
  defp frontmatter(text) when is_binary(text) do
    {frontmatter, _body} = AgentDefinition.split_frontmatter(text)

    case YamlElixir.read_from_string(frontmatter) do
      {:ok, %{} = meta} -> meta
      _other -> %{}
    end
  end

  defp frontmatter(_text), do: %{}

  # -- the cluster ----------------------------------------------------------------

  # An exit is an answer, as it is for `Troupe.Plane.Gitops.list/1`: a cluster that did not
  # answer must not take the pass down with it.
  defp fetch(name) do
    with {:ok, conn} <- Provision.connection() do
      operation =
        K8s.Client.get("v1", "ConfigMap", namespace: Provision.namespace(), name: name)

      case K8s.Client.run(conn, operation) do
        {:ok, map} -> {:ok, map}
        {:error, %K8s.Client.APIError{reason: "NotFound"}} -> {:error, :not_found}
        {:error, %K8s.Client.APIError{reason: "Forbidden"}} -> {:error, :forbidden}
        {:error, reason} -> {:error, reason}
      end
    end
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end
end
