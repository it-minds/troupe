defmodule Troupe.Config.Layers do
  @moduledoc """
  The files and the environment a configuration is made of, each read, checked against
  `Troupe.Config.Schema` and merged, with a record of which layer set what.

  Lowest first: the organisation's defaults (`Troupe.Config.Org`: a managed file, then
  the cached copy of a plane's document), the user's `config.yaml`, the workspace's
  `.troupe/config.yaml`, its `.troupe/config.local.yaml` (git-ignored, for one person's
  settings in one repository), then `TROUPE_*`. The command line comes after, in
  `Troupe.Config`, because it arrives as struct fields rather than as a file, and what
  the organisation enforces after that (Decision 869): `enforced` here, which
  `Troupe.Config.Org.hold/2` holds the configuration to.

  Each file is read the same way:

    1. parsed; a file that is not YAML, or not a map, refuses the load;
    2. `version` checked; a file for a newer Troupe refuses the load;
    3. old spellings moved to the new ones, each with a warning, and a file using both
       spellings of one setting refused;
    4. every key checked against the schema: an unknown key warns and is dropped (keys
       starting with `x-` pass), a value of the wrong type refuses the load, and every
       `{env:VAR}` is read from the environment;
    5. the keys a file may not set dropped with a warning: a `:trusted` key from a
       workspace that is not trusted, a `:user` key from anywhere but the user file.

  Then merged as RFC 7396 says: maps merge by key, `null` removes a key, anything else
  (a list included) replaces. A project that adds one provider keeps the user's others.

  An `{env:VAR}` whose variable is not set is kept as `{:unset_env, var, raw}` through
  the merge, so that a later layer can still replace it. What is left afterwards refuses
  the provider or MCP server it belongs to, or, anywhere else, the load.
  """

  alias Troupe.Config.{Issue, Migrate, Org, Permissions, Schema, Trust}
  alias Troupe.LLM.ProviderType
  alias Troupe.Protocol.{Organisation, PermissionRule, Sensitive}

  # `:profile` and `:session` are a pod's: what its worker profile set, which is its
  # environment, and the terms the session was created with (`Troupe.Config.resolve/3`'s
  # `:sources`).
  @type layer ::
          :default
          | :org
          | :user
          | :project
          | :local
          | :env
          | :cli
          | :enforced
          | :profile
          | :session

  @typedoc "One value one layer gave one key: the ladder `--explain` shows."
  @type entry :: %{
          layer: layer(),
          source: String.t() | nil,
          value: term(),
          raw: String.t() | nil,
          ignored: String.t() | nil
        }

  defmodule Result do
    @moduledoc "What reading the layers found."
    defstruct values: %{},
              ladder: %{},
              files: [],
              extra: %{},
              trusted?: false,
              workspace: nil,
              refused: %{session: nil, providers: %{}, mcp: %{}},
              # What the organisation enforces, by key path: `%{value, source}`.
              enforced: %{},
              # Every file's per-tool rules, each with its layer and file
              # (`Troupe.Config.Permissions`): kept from every scope, not merged.
              rules: [],
              # A sensitive session on this computer (#1239): the organisation's enforced
              # `sensitive` and the user file's, as one, each rule with where it came from,
              # or `nil` where neither says anything (`sensitive/3`). Never on a pod.
              sensitive: nil,
              # The organisation's memory documents in force, and where they came from
              # (`Troupe.PlaneMemory`): set as the configuration is resolved.
              memory: nil,
              warnings: [],
              refusals: [],
              errors: []

    @type t :: %__MODULE__{}

    # Its values and ladder hold every key a file or the environment gave, a provider's
    # among them, and a running session keeps it (`Troupe.Session.resolved/1`), so a crash
    # report or a status that prints it prints which files it read and how much they set,
    # never a value.
    defimpl Inspect do
      def inspect(result, opts) do
        Inspect.Algebra.concat([
          "#Troupe.Config.Layers.Result<",
          Inspect.Algebra.to_doc(
            [
              workspace: result.workspace,
              trusted?: result.trusted?,
              files: Enum.map(result.files, & &1.path),
              keys: map_size(result.ladder),
              rules: length(result.rules)
            ],
            opts
          ),
          ", values redacted>"
        ])
      end
    end
  end

  @env [
    {"TROUPE_PROVIDER", ["provider"]},
    {"TROUPE_BASE_URL", ["base_url"]},
    {"TROUPE_API_KEY", ["api_key"]},
    {"TROUPE_AUTH", ["auth"]},
    {"TROUPE_AUTH_TOKEN", :bearer},
    {"TROUPE_MODEL", ["models", "default"]},
    {"TROUPE_SMALL_MODEL", ["models", "cheap"]},
    {"TROUPE_EXPENSIVE_MODEL", ["models", "expensive"]},
    # JSON, the shape `models.prices` has in a file: how a profile hands its pods the
    # prices of the models it serves, since a pod has no file of its own.
    {"TROUPE_MODEL_PRICES", {:json, ["models", "prices"]}},
    # A whole number: how a profile's `llm.maxTokens` reaches its pods.
    {"TROUPE_MAX_TOKENS", {:integer, ["max_tokens"]}},
    # One of the effort words: how a profile's `llm.maxEffort` reaches its pods.
    {"TROUPE_MAX_EFFORT", ["max_effort"]},
    {"TROUPE_FAKE_SCRIPT", ["fake_script"]},
    # Issue #465's settings, which is how a live bench is run with one changed without a
    # file of the person's being changed (Decisions 815 and 863).
    {"TROUPE_THINKING_BINDING", ["thinking_binding"]},
    {"TROUPE_SYSTEM_PROMPT", ["system_prompt"]}
  ]

  @env_reference ~r/\{env:([A-Za-z_][A-Za-z0-9_]*)\}/

  @doc """
  Read every layer for a workspace (`nil`: the user file and the environment only).

  Options: `:trust` — `:never` for a session on a pod, which reads no gated key from a
  project's file whatever the user file says, and no organisation layer, since a pod's
  configuration is its profile's; `:user_path` — the user file, when it is not
  `Troupe.Config.user_path/0`.
  """
  @spec read(Path.t() | nil, keyword()) :: Result.t()
  def read(workspace, opts \\ []) do
    user_path = Keyword.get_lazy(opts, :user_path, &Troupe.Config.user_path/0)
    user = user_path |> file_layer_user() |> relative_trust(user_path)
    org = organisation(Keyword.put(opts, :user_path, user_path))

    trusted? =
      cond do
        is_nil(workspace) -> false
        Keyword.get(opts, :trust) == :never -> false
        true -> Trust.trusted?(workspace, trust_list(user.values))
      end

    ctx = %{trusted?: trusted?, pod?: Keyword.get(opts, :trust) == :never, user_path: user_path, workspace: workspace}

    workspace_layers =
      if workspace do
        dir = Troupe.Paths.project_dir(workspace)

        [
          file_layer(:project, Path.join(dir, "config.yaml"), ctx),
          file_layer(:local, Path.join(dir, "config.local.yaml"), ctx)
        ]
      else
        []
      end

    layers = org.layers ++ [user | workspace_layers] ++ [env_layer()]
    start = %Result{trusted?: trusted?, workspace: workspace, enforced: org.enforced, warnings: org.warnings}

    result =
      Enum.reduce(layers, start, fn layer, acc ->
        %{
          acc
          | values: merge(acc.values, layer.values),
            ladder: Enum.reduce(layer.entries, acc.ladder, &record/2),
            files: acc.files ++ List.wrap(layer[:file]),
            extra: Map.merge(acc.extra, layer.extra),
            warnings: acc.warnings ++ layer.warnings,
            errors: acc.errors ++ layer.errors
        }
      end)

    rules =
      Enum.flat_map(org.layers ++ [user | workspace_layers], &rules(&1, ctx)) ++
        Enum.flat_map(org.layers, &enforced_rules/1)

    sensitive = sensitive(ctx, org.layers, user)

    %{
      result
      | rules: rules,
        sensitive: sensitive.spec,
        warnings: result.warnings ++ sensitive.warnings,
        errors: result.errors ++ sensitive.errors
    }
    |> unresolved()
    |> servers()
    |> endpoints()
    |> prices()
  end

  # -- a sensitive session on this computer ------------------------------------------

  # What marks a session here sensitive and what a sensitive one is refused, from the two
  # files that may say it: what the organisation enforces, first, and the user's own file,
  # which adds rules to both lists and may tighten `sharing` and not loosen it. A looser
  # word is kept as written, does nothing, and is said. `marked_by` with no `deny` in
  # either is refused, so the choice is explicit, as on a worker profile.
  defp sensitive(%{pod?: true}, _org_layers, _user), do: %{spec: nil, warnings: [], errors: []}

  defp sensitive(_ctx, org_layers, user) do
    given =
      for(%{file: %{path: path}, enforced_sensitive: %{} = value} <- org_layers, do: {:enforced, path, value}) ++
        case user.values["sensitive"] do
          %{} = value -> [{:user, user.file.path, value}]
          _none -> []
        end

    case given do
      [] -> %{spec: nil, warnings: [], errors: []}
      given -> sensitive_spec(given)
    end
  end

  defp sensitive_spec(given) do
    marked_by = Enum.flat_map(given, fn {origin, path, value} -> sensitive_rules(value["marked_by"], origin, path) end)
    deny = Enum.flat_map(given, fn {origin, path, value} -> sensitive_rules(value["deny"], origin, path) end)

    enforced =
      for {:enforced, path, %{"sharing" => word}} <- given, is_binary(word), do: %{value: word, layer: :enforced, source: path}

    held = Enum.reduce(enforced, nil, fn entry, held -> tighter_entry(held, entry) end)
    {sharing, warnings} = user_sharing(Enum.find(given, &user_sharing?/1), held)

    spec = %{
      marked_by: marked_by,
      deny: deny,
      sharing: (sharing && sharing.value) || "allow",
      sharing_from: sharing && Map.take(sharing, [:layer, :source]),
      profile: nil
    }

    %{spec: spec, warnings: warnings, errors: explicit(spec, given)}
  end

  defp user_sharing?({:user, _path, %{"sharing" => word}}), do: is_binary(word)
  defp user_sharing?(_given), do: false

  defp user_sharing({:user, path, %{"sharing" => word}}, held) do
    user = %{value: word, layer: :user, source: path}

    if held && Sensitive.looser?(word, held.value),
      do: {held, [issue(:warning, path, nil, "sensitive.sharing", looser(word, held))]},
      else: {tighter_entry(held, user), []}
  end

  defp user_sharing(nil, held), do: {held, []}

  defp sensitive_rules(texts, origin, path) when is_list(texts),
    do: %{"deny" => texts} |> Permissions.from(:sensitive, path) |> Enum.map(&Map.put(&1, :origin, origin))

  defp sensitive_rules(_none, _origin, _path), do: []

  # The tighter of two, the first where they are the same: the organisation's.
  defp tighter_entry(nil, entry), do: entry
  defp tighter_entry(held, entry), do: if(Sensitive.looser?(held.value, entry.value), do: entry, else: held)

  defp looser(word, held),
    do:
      "sensitive.sharing is #{word}, looser than the #{held.value} your organisation enforces " <>
        "(#{Troupe.Paths.display(held.source)}); #{held.value} holds, and your file may only tighten it"

  defp explicit(%{marked_by: [_ | _], deny: []}, given) do
    {_origin, path, _value} = Enum.find(Enum.reverse(given), &marks?/1)

    [
      issue(
        :error,
        path,
        nil,
        "sensitive.deny",
        "sensitive.marked_by is set and sensitive.deny is not: say which tools a sensitive session is " <>
          "refused in sensitive.deny, such as [publish_artifact, web_fetch, remember], or take marked_by out"
      )
    ]
  end

  defp explicit(_spec, _given), do: []

  defp marks?({_origin, _path, %{"marked_by" => [_ | _]}}), do: true
  defp marks?(_given), do: false

  # A file's rules, an `allow` from a workspace's file marked as a key it may not set is:
  # only in a trusted workspace, and never on a pod.
  defp rules(%{file: %{layer: layer, path: path}, values: values}, ctx) do
    ignored =
      cond do
        layer not in [:project, :local] -> nil
        ctx.pod? -> reason(:pod, "it", ctx)
        not ctx.trusted? -> reason(:untrusted, "it", ctx)
        true -> nil
      end

    Permissions.from(values["permissions"], layer, path, ignored)
  end

  defp rules(_layer, _ctx), do: []

  defp enforced_rules(%{file: %{path: path}, enforced_rules: permissions}),
    do: Permissions.from(permissions, :enforced, path)

  defp enforced_rules(_layer), do: []

  @doc "The user file's trust list, as written."
  @spec trust_list(map()) :: [String.t()]
  def trust_list(values) do
    case Map.get(values, "trusted_workspaces") do
      list when is_list(list) -> Enum.filter(list, &is_binary/1)
      _ -> []
    end
  end

  # A relative path could mean any directory depending on where Troupe was started, so
  # it trusts nothing, and says so.
  defp relative_trust(user, user_path) do
    relative = Enum.reject(trust_list(user.values), &Trust.absolute?/1)

    warnings =
      Enum.map(relative, fn entry ->
        issue(
          :warning,
          user_path,
          nil,
          "trusted_workspaces",
          "trusted_workspaces entry #{inspect(entry)} is not an absolute path, and trusts nothing; write it in full, or from ~"
        )
      end)

    %{user | warnings: user.warnings ++ warnings}
  end

  # -- the organisation -------------------------------------------------------------

  @doc """
  The organisation's layer (Decision 869): a layer for the managed file, and one for the
  cached copy of a plane's document when there is one, each with its defaults as a file's
  values and what it enforces; and the two enforced sets as one, by key path. Where both
  enforce a key the stricter holds, and where both fix one (`provider`, `base_url`) the
  managed file's does, with a warning: it is the one a person cannot change.

  Nothing on a pod (`trust: :never`), whose configuration is its profile's.
  """
  @spec organisation(keyword()) :: %{layers: [map()], enforced: map(), warnings: [Issue.t()]}
  def organisation(opts \\ []) do
    if Keyword.get(opts, :trust) == :never do
      %{layers: [], enforced: %{}, warnings: []}
    else
      user_path = Keyword.get_lazy(opts, :user_path, &Troupe.Config.user_path/0)
      ctx = %{trusted?: true, pod?: false, user_path: user_path, workspace: nil}
      layers = [managed_layer(Org.managed_path(), ctx) | List.wrap(plane_layer(Org.cache_path(), ctx))]
      {enforced, warnings} = combine(layers)
      %{layers: layers, enforced: enforced, warnings: warnings}
    end
  end

  defp empty_layer, do: %{values: %{}, entries: [], extra: %{}, warnings: [], errors: [], enforced: %{}}

  defp managed_layer(path, ctx) do
    file = %{layer: :org, path: path, exists?: false}

    case parse(path) do
      :absent -> Map.put(empty_layer(), :file, file)
      {:error, issue} -> empty_layer() |> Map.put(:errors, [issue]) |> Map.put(:file, %{file | exists?: true})
      {:ok, map, text} -> map |> org_document(path, text, ctx) |> Map.put(:file, %{file | exists?: true})
    end
  end

  # The plane's document names the plane as its source, which is what a person is shown:
  # the cache is where it is kept, not where it came from.
  defp plane_layer(cache, ctx) do
    case Org.read_cache(cache) do
      :absent ->
        nil

      {:error, why} ->
        empty_layer()
        |> Map.put(:warnings, [issue(:warning, cache, nil, nil, "the organisation's document " <> why)])
        |> Map.put(:file, %{layer: :org, path: cache, exists?: true})

      {:ok, cached} ->
        cached
        |> Map.take(["defaults", "enforced"])
        |> org_document(cached["plane_url"], nil, ctx)
        |> Map.update!(:warnings, &(&1 ++ expired(cached, cache)))
        |> Map.put(:file, %{
          layer: :org,
          path: cached["plane_url"],
          exists?: true,
          cache: cache,
          fetched_at: cached["fetched_at"]
        })
    end
  end

  # A signed copy past its time still holds, and says so once (`Org.read_cache/1`).
  defp expired(%{"expired" => at, "plane_url" => plane}, cache) when is_binary(at),
    do: [
      issue(
        :warning,
        cache,
        nil,
        nil,
        "the organisation's document from #{plane} was the plane's word until #{at}, and holds " <>
          "until the plane is reached again (troupe config pull)"
      )
    ]

  defp expired(_cached, _cache), do: []

  @org_keys ~w(version $schema defaults enforced)

  # One format for the managed file and a plane's document: `defaults:`, checked as any
  # file is, and `enforced:`, which only the keys the schema marks may be in.
  defp org_document(map, source, text, ctx) do
    case check_version(map, source, text) do
      {:error, issue} ->
        %{empty_layer() | errors: [issue]}

      :ok ->
        unknown =
          for key <- map |> Map.keys() |> Enum.sort(),
              key not in @org_keys and not String.starts_with?(key, "x-"),
              do:
                issue(
                  :warning,
                  source,
                  line_of(text, [key]),
                  key,
                  "#{key} is not part of an organisation's file, and is ignored; " <>
                    "a setting goes under defaults: or enforced:"
                )

        {defaults_map, misplaced} = misplaced_sensitive(map["defaults"], source, text)
        defaults = defaults_section(defaults_map, source, text, ctx)
        # `sensitive` is a whole block the organisation holds, not a value held to a limit.
        {sensitive, sensitive_found} = enforced_sensitive(map["enforced"], source, text)
        enforced = enforced_section(without_sensitive(map["enforced"]), source, text)
        # The rules it enforces are added to every other file's, not held as a limit.
        {rules, set} = Map.pop(enforced.set, ["permissions"])

        %{
          defaults
          | warnings: unknown ++ misplaced ++ defaults.warnings ++ enforced.warnings ++ sensitive_found.warnings,
            errors: defaults.errors ++ enforced.errors ++ sensitive_found.errors
        }
        |> Map.put(:enforced, set)
        |> Map.put(:enforced_rules, rules && rules.value)
        |> Map.put(:enforced_sensitive, sensitive)
    end
  end

  # A sensitive session's rules are the organisation's to enforce or a person's own to
  # add: a default a person could take away would be neither.
  defp misplaced_sensitive(%{"sensitive" => _given} = defaults, source, text) do
    {Map.delete(defaults, "sensitive"),
     [
       issue(
         :warning,
         source,
         line_of(text, ["defaults", "sensitive"]),
         "defaults.sensitive",
         "defaults.sensitive is ignored: sensitive goes under enforced:, where people's own files may add to it and not take from it"
       )
     ]}
  end

  defp misplaced_sensitive(defaults, _source, _text), do: {defaults, []}

  defp enforced_sensitive(%{"sensitive" => value}, source, text) when not is_nil(value) do
    {block, offset} = block(text, "enforced")
    {checked, found} = check_value(value, Schema.at(["sensitive"]), ["sensitive"], source, block)

    {if(found.errors == [] and is_map(checked), do: checked),
     %{
       warnings: Enum.map(found.warnings, &within(&1, "enforced", offset)),
       errors: Enum.map(found.errors, &within(&1, "enforced", offset))
     }}
  end

  defp enforced_sensitive(_enforced, _source, _text), do: {nil, %{warnings: [], errors: []}}

  defp without_sensitive(%{} = enforced), do: Map.delete(enforced, "sensitive")
  defp without_sensitive(enforced), do: enforced

  defp defaults_section(nil, _source, _text, _ctx), do: empty_layer()

  defp defaults_section(map, source, text, ctx) when is_map(map) do
    {block, offset} = block(text, "defaults")
    checked = check_keys(:org, source, map, block, ctx)

    %{
      checked
      | warnings: Enum.map(checked.warnings, &within(&1, "defaults", offset)),
        errors: Enum.map(checked.errors, &within(&1, "defaults", offset))
    }
  end

  defp defaults_section(other, source, text, _ctx) do
    message = "defaults must be a map of settings, one `key: value` per line, not #{kind(other)}"
    %{empty_layer() | errors: [issue(:error, source, line_of(text, ["defaults"]), "defaults", message)]}
  end

  defp enforced_section(nil, _source, _text), do: %{set: %{}, warnings: [], errors: []}

  defp enforced_section(map, source, text) when is_map(map) do
    {block, offset} = block(text, "enforced")

    found =
      map
      |> Enum.sort()
      |> Enum.reduce(%{set: %{}, warnings: [], errors: []}, &enforce_entry(&1, &2, source, block))

    %{
      found
      | warnings: Enum.map(found.warnings, &within(&1, "enforced", offset)),
        errors: Enum.map(found.errors, &within(&1, "enforced", offset))
    }
  end

  defp enforced_section(other, source, text) do
    message = "enforced must be a map of settings, one `key: value` per line, not #{kind(other)}"
    %{set: %{}, warnings: [], errors: [issue(:error, source, line_of(text, ["enforced"]), "enforced", message)]}
  end

  # A key the schema does not mark is not enforced, with the reason the plane refuses it
  # with; an enforced value is written out, never read from the environment, which is
  # the person's to set; and its type is checked as a file's is.
  defp enforce_entry({key, value}, acc, source, text) do
    spec = Enum.find(Schema.keys(), &(&1.key == key))
    line = line_of(text, [key])

    cond do
      String.starts_with?(key, "x-") or is_nil(value) ->
        acc

      is_nil(spec) or is_nil(spec.enforce) ->
        %{acc | warnings: acc.warnings ++ [issue(:warning, source, line, key, Organisation.refusal(key) <> "; it is not enforced")]}

      is_binary(value) and value =~ @env_reference ->
        message =
          "#{key} reads #{value}; an enforced value is written out in full, since the environment is the person's to set"

        %{acc | errors: acc.errors ++ [issue(:error, source, line, key, message)]}

      true ->
        {checked, found} = check_value(value, spec, [key], source, text)

        if found.errors == [],
          do: %{acc | set: Map.put(acc.set, [key], %{value: checked, source: source}), warnings: acc.warnings ++ found.warnings},
          else: %{acc | errors: acc.errors ++ found.errors}
    end
  end

  # The lines under a top-level key, and the line it is on, so that what is found in a
  # section is found at its line in the file.
  defp block(nil, _key), do: {nil, 0}

  defp block(text, key) do
    case line_of(text, [key]) do
      nil ->
        {nil, 0}

      n ->
        lines =
          text
          |> String.split("\n")
          |> Enum.drop(n)
          |> Enum.take_while(&(not content?(&1) or indent(&1) > 0))

        {Enum.join(lines, "\n"), n}
    end
  end

  defp within(%Issue{} = issue, section, offset) do
    %{
      issue
      | line: issue.line && issue.line + offset,
        key: issue.key && "#{section}.#{issue.key}",
        message: "#{section}: " <> issue.message
    }
  end

  defp combine(layers) do
    Enum.reduce(layers, {%{}, []}, fn layer, acc ->
      layer.enforced |> Enum.sort() |> Enum.reduce(acc, &combine_entry/2)
    end)
  end

  defp combine_entry({[key] = path, entry}, {enforced, warnings}) do
    case Map.fetch(enforced, path) do
      :error ->
        {Map.put(enforced, path, entry), warnings}

      {:ok, %{value: value}} when value == entry.value ->
        {enforced, warnings}

      {:ok, held} ->
        both(Organisation.kind(key), key, held, entry, {enforced, warnings})
    end
  end

  defp both(:fixed, key, held, entry, {enforced, warnings}) do
    message =
      "#{key} is enforced as #{show(entry.value)} here, and as #{show(held.value)} by " <>
        "#{Troupe.Paths.display(held.source)}, which holds: the managed file is the one a person cannot change"

    {enforced, warnings ++ [issue(:warning, entry.source, nil, "enforced.#{key}", message)]}
  end

  defp both(kind, key, held, entry, {enforced, warnings}) do
    stricter = if Organisation.exceeds?(kind, held.value, entry.value), do: entry, else: held
    {Map.put(enforced, [key], stricter), warnings}
  end

  # -- one file -------------------------------------------------------------------

  defp file_layer_user(path), do: file_layer(:user, path, %{trusted?: true, pod?: false, user_path: path, workspace: nil})

  defp file_layer(layer, path, ctx) do
    base = %{values: %{}, entries: [], extra: %{}, warnings: [], errors: []}

    case parse(path) do
      :absent ->
        Map.put(base, :file, %{layer: layer, path: path, exists?: false})

      {:error, issue} ->
        %{base | errors: [issue]} |> Map.put(:file, %{layer: layer, path: path, exists?: true})

      {:ok, map, text} ->
        checked = check_file(layer, path, map, text, ctx)
        Map.put(checked, :file, %{layer: layer, path: path, exists?: true})
    end
  end

  @doc """
  Check one file's map as the loader would, without the environment or the other
  layers: what `troupe config validate PATH` reports. `layer` decides which keys the file
  may set; a workspace file is checked as if its workspace were trusted, because whether
  it is depends on the machine, not the file. `:org` is an organisation's managed file,
  with its `defaults:` and `enforced:` sections.
  """
  @spec check(Troupe.Config.Layers.layer(), Path.t()) :: %{warnings: [Issue.t()], errors: [Issue.t()]}
  def check(layer, path) do
    ctx = %{trusted?: true, pod?: false, user_path: nil, workspace: nil}

    case parse(path) do
      :absent ->
        %{warnings: [], errors: [issue(:error, path, nil, nil, "does not exist")]}

      {:error, issue} ->
        %{warnings: [], errors: [issue]}

      {:ok, map, text} when layer == :org ->
        checked = org_document(map, path, text, ctx)
        %{warnings: checked.warnings, errors: checked.errors}

      {:ok, map, text} ->
        checked = check_file(layer, path, map, text, ctx)
        %{warnings: checked.warnings, errors: checked.errors}
    end
  end

  @doc """
  Check an organisation's document as the loader would read it, `source` naming where it
  came from: what a plane's answer is put through before the daemon saves it.
  """
  @spec check_organisation(map(), String.t()) :: %{warnings: [Issue.t()], errors: [Issue.t()]}
  def check_organisation(document, source) when is_map(document) do
    ctx = %{trusted?: true, pod?: false, user_path: nil, workspace: nil}
    checked = org_document(stringify_keys(document), source, nil, ctx)
    %{warnings: checked.warnings, errors: checked.errors}
  end

  @doc """
  Check a map as `check/2` checks a file, before anything is written: what a client
  sets through the daemon (`Troupe.Config.Settings.set/4`) is held to what the loader
  would take back.
  """
  @spec check_map(Troupe.Config.Layers.layer(), map()) :: %{warnings: [Issue.t()], errors: [Issue.t()]}
  def check_map(layer, map) when is_map(map) do
    checked =
      check_file(layer, nil, stringify_keys(map), nil, %{trusted?: true, pod?: false, user_path: nil, workspace: nil})

    %{warnings: checked.warnings, errors: checked.errors}
  end

  @doc false
  @spec parse(Path.t()) :: :absent | {:ok, map(), String.t()} | {:error, Issue.t()}
  def parse(path) do
    case File.read(path) do
      {:error, :enoent} ->
        :absent

      {:error, reason} ->
        {:error, issue(:error, path, nil, nil, "could not be read: #{:file.format_error(reason)}")}

      {:ok, text} ->
        case YamlElixir.read_from_string(text) do
          {:ok, map} when is_map(map) ->
            {:ok, stringify_keys(map), text}

          {:ok, nil} ->
            {:ok, %{}, text}

          {:ok, other} ->
            {:error,
             issue(:error, path, nil, nil, "must be a map of settings, one `key: value` per line, not #{kind(other)}")}

          {:error, error} ->
            {:error,
             issue(
               :error,
               path,
               Map.get(error, :line),
               nil,
               "is not valid YAML (#{Map.get(error, :message, "malformed")}); fix it, or move it aside"
             )}
        end
    end
  end

  defp check_file(layer, path, map, text, ctx) do
    case check_version(map, path, text) do
      :ok -> check_keys(layer, path, map, text, ctx)
      {:error, issue} -> %{values: %{}, entries: [], extra: %{}, warnings: [], errors: [issue]}
    end
  end

  defp check_keys(layer, path, map, text, ctx) do
    {renamed, moves, conflicts} = Migrate.rename(map)

    alias_warnings =
      Enum.map(moves, fn {old, new} ->
        issue(
          :warning,
          path,
          line_of(text, old),
          Enum.join(old, "."),
          "#{Enum.join(old, ".")} is the old spelling of #{describe_new(old, new)}; " <>
            "it works until version 2, and `troupe config migrate` rewrites it"
        )
      end)

    conflict_errors =
      Enum.map(conflicts, fn {old, new, message} ->
        issue(:error, path, line_of(text, old), Enum.join(new, "."), message)
      end)

    walked = walk(renamed, path, text)
    gated = gate(walked, layer, path, ctx)

    %{
      values: gated.values,
      entries: Enum.map(gated.entries, &Map.merge(&1, %{layer: layer, source: path})),
      extra: gated.extra,
      warnings: alias_warnings ++ gated.warnings,
      errors: conflict_errors ++ walked.errors
    }
  end

  defp describe_new(["auth_token"], _new), do: "api_key with auth: bearer"
  defp describe_new(["providers", _name, "auth_token"], _new), do: "api_key with auth: bearer"
  defp describe_new(_old, new), do: Enum.join(new, ".")

  defp check_version(map, path, text) do
    case Map.get(map, "version") do
      nil ->
        :ok

      version when is_integer(version) and version == 1 ->
        :ok

      version when is_integer(version) and version > 1 ->
        {:error,
         issue(
           :error,
           path,
           line_of(text, ["version"]),
           "version",
           "was written for a newer Troupe (version #{version}); this one reads version #{Schema.version()}. " <>
             "Upgrade Troupe, or keep a copy of the file for it and write this one for version #{Schema.version()}"
         )}

      other ->
        {:error,
         issue(:error, path, line_of(text, ["version"]), "version", "version must be #{Schema.version()}, not #{show(other)}")}
    end
  end

  # -- the walk -------------------------------------------------------------------

  defp walk(map, path, text) do
    acc = %{values: %{}, entries: [], extra: %{}, warnings: [], errors: []}

    Enum.reduce(map, acc, fn {key, value}, acc ->
      cond do
        String.starts_with?(key, "x-") ->
          %{acc | extra: Map.put(acc.extra, key, value)}

        spec = Enum.find(Schema.keys(), &(&1.key == key)) ->
          {value, found} = check_value(value, spec, [key], path, text)
          merge_found(acc, key, value, found)

        true ->
          %{acc | warnings: acc.warnings ++ [unknown(path, text, [key])]}
      end
    end)
  end

  defp merge_found(acc, key, value, found) do
    %{
      acc
      | values: if(found.errors == [], do: Map.put(acc.values, key, value), else: acc.values),
        entries: acc.entries ++ found.entries,
        warnings: acc.warnings ++ found.warnings,
        errors: acc.errors ++ found.errors
    }
  end

  defp unknown(path, text, key_path) do
    key = List.last(key_path)
    parent = Enum.drop(key_path, -1)
    suggestion = Schema.suggest(key, Schema.known_keys(parent))
    shown = Enum.join(key_path, ".")

    hint =
      if suggestion,
        do: "did you mean #{Enum.join(parent ++ [suggestion], ".")}?",
        else: "remove it, or name it x-#{key} to keep it as a note"

    issue(:warning, path, line_of(text, key_path), shown, "#{shown} is not a setting Troupe knows, and is ignored; #{hint}")
  end

  # Returns the value as it will be merged — `{env:VAR}` read, `{:unset_env, ...}` for
  # one that is not set — and what was found on the way: the leaves for the ladder,
  # unknown keys below this one, and type errors.
  defp check_value(nil, _spec, key_path, _path, _text),
    do: {nil, %{entries: [leaf(key_path, nil, nil)], warnings: [], errors: []}}

  defp check_value(value, %{type: {:object, children}}, key_path, path, text) when is_map(value) do
    start = if value == %{}, do: empty(key_path), else: found()

    Enum.reduce(value, {%{}, start}, fn {key, child}, acc ->
      check_child(acc, key, child, Enum.find(children, &(&1.key == key)), key_path, path, text)
    end)
  end

  defp check_value(value, %{type: {:map, value_type}} = spec, key_path, path, text) when is_map(value) do
    entry = %{spec | type: value_type}
    start = if value == %{}, do: empty(key_path), else: found()

    Enum.reduce(value, {%{}, start}, fn {name, child}, acc ->
      check_entry(acc, name, child, entry, key_path, path, text)
    end)
  end

  # Per-tool rules (#658), each read as `Troupe.Protocol.PermissionRule` reads it and
  # refused with what to write instead. Written out, never read from the environment.
  defp check_value(value, %{type: {:list, :rule}}, key_path, path, text) when is_list(value) do
    shown = Enum.join(key_path, ".")
    line = line_of(text, key_path)

    {errors, warnings} =
      Enum.reduce(value, {[], []}, fn item, {errors, warnings} ->
        case PermissionRule.parse(item) do
          {:ok, rule} ->
            {errors, warnings ++ rule_notes(rule, List.last(key_path), shown, line, path)}

          {:error, why} ->
            {errors ++ [issue(:error, path, line, shown, "#{shown}: #{why}")], warnings}
        end
      end)

    {value, %{entries: [leaf(key_path, value, nil)], warnings: warnings, errors: errors}}
  end

  defp check_value(value, %{type: {:list, item}} = spec, key_path, path, text) when is_list(value) do
    checked = Enum.map(value, &interpolate/1)

    errors =
      checked
      |> Enum.reject(&ok_type?(&1, item))
      |> Enum.take(1)
      |> Enum.map(fn bad ->
        issue(
          :error,
          path,
          line_of(text, key_path),
          Enum.join(key_path, "."),
          "#{Enum.join(key_path, ".")} must be #{Schema.describe_type(spec.type)}; #{show(bad)} is not #{Schema.describe_type(item)}"
        )
      end)

    {checked, %{entries: [leaf(key_path, checked, raw_of(value))], warnings: [], errors: errors}}
  end

  defp check_value(value, spec, key_path, path, text) do
    raw = if is_binary(value) and value =~ @env_reference, do: value
    value = interpolate(value)
    shown = Enum.join(key_path, ".")

    cond do
      ok_type?(value, spec.type) ->
        {value, %{entries: [leaf(key_path, value, raw)], warnings: [], errors: []}}

      spec.type == :boolean and Schema.yaml11_boolean(value) != :error ->
        {:ok, boolean} = Schema.yaml11_boolean(value)

        warning =
          issue(
            :warning,
            path,
            line_of(text, key_path),
            shown,
            "#{shown}: #{value} is read as #{boolean}; write #{boolean}, since YAML 1.2 reads #{value} as a word, " <>
              "and `troupe config migrate` rewrites it"
          )

        {boolean, %{entries: [leaf(key_path, boolean, nil)], warnings: [warning], errors: []}}

      true ->
        {value, %{found() | errors: [type_error(value, spec, shown, line_of(text, key_path), path)]}}
    end
  end

  # A rule for a name near a built-in tool's and not one is a typo, kept since a host may
  # add a tool of that name; and an `ask` or `allow` for a tool that runs inside the agent,
  # which never asks, does nothing. Both are said.
  defp rule_notes(rule, action, shown, line, path) do
    builtins = Troupe.Tools.builtins()
    # With the two a session adds where it has them: its skills' tool and a loop's verdict.
    # And `publish_artifact`, which a daemon signed in to a plane adds.
    names = Enum.map(builtins, &elem(&1, 0)) ++ ["skill", "goal_complete", "publish_artifact"]

    cond do
      action in ["ask", "allow"] and {rule.tool, :inline} in builtins ->
        [
          issue(:warning, path, line, shown, "#{shown}: #{rule.tool} runs inside the agent and never asks, so only a deny rule applies to it")
        ]

      rule.tool == "mcp" or rule.tool in names ->
        []

      near = Schema.suggest(rule.tool, names) ->
        [issue(:warning, path, line, shown, "#{shown}: #{rule.tool} is not a tool Troupe has; did you mean #{near}?")]

      true ->
        []
    end
  end

  # One key of an object: an `x-` key passes, an unknown one warns, and a known one is
  # checked, and kept unless it is wrong.
  defp check_child({acc, found}, "x-" <> _note, _child, _spec, _key_path, _path, _text), do: {acc, found}

  defp check_child({acc, found}, key, _child, nil, key_path, path, text),
    do: {acc, %{found | warnings: found.warnings ++ [unknown(path, text, key_path ++ [key])]}}

  defp check_child(acc, key, child, spec, key_path, path, text),
    do: check_entry(acc, key, child, spec, key_path, path, text)

  # One entry of a map of names, where any name is a name.
  defp check_entry({acc, found}, name, child, spec, key_path, path, text) do
    {checked, child_found} = check_value(child, spec, key_path ++ [name], path, text)
    acc = if child_found.errors == [], do: Map.put(acc, name, checked), else: acc
    {acc, add(found, child_found)}
  end

  defp type_error(value, %{type: {:enum, values}}, shown, line, path) do
    hint = shown |> String.split(".") |> Schema.hint(value)
    issue(:error, path, line, shown, "#{shown} must be one of #{Enum.join(values, ", ")}, not #{show(value)}#{hint}")
  end

  defp type_error(value, spec, shown, line, path),
    do: issue(:error, path, line, shown, "#{shown} must be #{Schema.describe_type(spec.type)}, not #{show(value)}")

  defp found, do: %{entries: [], warnings: [], errors: []}
  defp empty(key_path), do: %{entries: [leaf(key_path, %{}, nil)], warnings: [], errors: []}

  defp add(a, b),
    do: %{entries: a.entries ++ b.entries, warnings: a.warnings ++ b.warnings, errors: a.errors ++ b.errors}

  defp leaf(key_path, value, raw), do: %{path: key_path, value: value, raw: raw, ignored: nil}

  # What the file said, when a list's values came from the environment: the reference is
  # not a secret, and is what a person needs to see to know where a value came from.
  defp raw_of(list) do
    if Enum.any?(list, &(is_binary(&1) and &1 =~ @env_reference)), do: inspect(list)
  end

  defp ok_type?(nil, _type), do: true
  defp ok_type?({:unset_env, _var, _raw}, type) when type in [:string, :effort], do: true
  defp ok_type?({:unset_env, _var, _raw}, {:enum, _values}), do: true
  defp ok_type?(value, :string), do: is_binary(value)
  defp ok_type?(value, :boolean), do: is_boolean(value)
  defp ok_type?(value, :version), do: value == 1
  defp ok_type?(value, :effort), do: (is_binary(value) and value != "") or (is_integer(value) and value > 0)
  defp ok_type?(value, :fraction), do: is_number(value) and value > 0 and value <= 1
  defp ok_type?(value, :price), do: is_number(value) and value >= 0
  defp ok_type?(value, :rule), do: match?({:ok, _rule}, PermissionRule.parse(value))
  defp ok_type?(value, {:integer, min}), do: is_integer(value) and value >= min
  defp ok_type?(value, {:enum, values}), do: is_binary(value) and value in values
  defp ok_type?(value, {:list, item}), do: is_list(value) and Enum.all?(value, &ok_type?(&1, item))
  defp ok_type?(value, {:map, _value_type}), do: is_map(value)
  defp ok_type?(value, {:object, _children}), do: is_map(value)

  # -- scope ----------------------------------------------------------------------

  defp gate(walked, :user, _path, _ctx), do: walked

  # The keys a workspace's file may not set here are dropped, each marked on the ladder
  # with why, and the file gets one warning for each reason, naming them all.
  defp gate(walked, _layer, path, ctx) do
    ignored =
      walked.values
      |> Map.keys()
      |> Enum.sort()
      |> Enum.group_by(&ignore_kind(Enum.find(Schema.keys(), fn spec -> spec.key == &1 end), ctx))
      |> Map.delete(nil)

    Enum.reduce(ignored, walked, fn {kind, keys}, acc ->
      %{
        acc
        | values: Map.drop(acc.values, keys),
          entries:
            Enum.map(acc.entries, fn entry ->
              if hd(entry.path) in keys, do: %{entry | ignored: reason(kind, "it", ctx)}, else: entry
            end),
          warnings:
            acc.warnings ++
              [issue(:warning, path, nil, Enum.join(keys, ", "), ignored_because(kind, keys, ctx))]
      }
    end)
  end

  defp ignore_kind(%{scope: :user}, _ctx), do: :user_only
  defp ignore_kind(%{scope: :trusted}, %{pod?: true}), do: :pod
  defp ignore_kind(%{scope: :trusted}, %{trusted?: false}), do: :untrusted
  defp ignore_kind(_spec, _ctx), do: nil

  # "auto_approve and mcp are ignored: " and the reason; a ladder entry has the reason.
  defp ignored_because(kind, [_one] = keys, ctx), do: "#{hd(keys)} is ignored: " <> reason(kind, "it", ctx)

  defp ignored_because(kind, keys, ctx) do
    {rest, [last]} = Enum.split(keys, -1)
    "#{Enum.join(rest, ", ")} and #{last} are ignored: " <> reason(kind, "them", ctx)
  end

  defp reason(:user_only, "it", ctx), do: "it is read only from the user's config.yaml#{at(ctx.user_path)}"
  defp reason(:user_only, "them", ctx), do: "they are read only from the user's config.yaml#{at(ctx.user_path)}"
  defp reason(:pod, pronoun, _ctx), do: "a session on the platform never reads #{pronoun} from a project's file"

  defp reason(:untrusted, pronoun, ctx) do
    "a project's file sets #{pronoun} only in a trusted workspace. To trust this one, run " <>
      "`#{Trust.command(ctx.workspace)}`, which adds it to trusted_workspaces in " <>
      Troupe.Paths.display(ctx.user_path)
  end

  defp at(nil), do: ""
  defp at(path), do: " (#{Troupe.Paths.display(path)})"

  # -- the environment ------------------------------------------------------------

  defp env_layer do
    Enum.reduce(@env, %{values: %{}, entries: [], extra: %{}, warnings: [], errors: []}, fn {var, target}, acc ->
      case System.get_env(var) do
        value when value in [nil, ""] -> acc
        value -> env_value(acc, var, target, value)
      end
    end)
  end

  defp env_value(acc, var, :bearer, value) do
    acc
    |> env_value(var, ["api_key"], value)
    |> env_value(var, ["auth"], "bearer")
  end

  # Checked as a file's value is, entry by entry, so a price with a word for a number is
  # refused naming the model, and an unknown key under one warns.
  defp env_value(acc, var, {:json, key_path}, value) do
    case Jason.decode(value) do
      {:ok, decoded} ->
        {checked, found} = check_value(decoded, Schema.at(key_path), key_path, var, nil)

        %{
          acc
          | values: if(found.errors == [], do: put_path(acc.values, key_path, checked), else: acc.values),
            entries: acc.entries ++ Enum.map(found.entries, &Map.merge(&1, %{layer: :env, source: var})),
            warnings: acc.warnings ++ found.warnings,
            errors: acc.errors ++ found.errors
        }

      {:error, _error} ->
        message =
          "#{var} sets #{Enum.join(key_path, ".")}, and must be JSON in the shape a file has, " <>
            ~s|such as {"<model>": {"input": 0.5, "output": 1.5}}; it is not JSON|

        %{acc | errors: acc.errors ++ [issue(:error, var, nil, Enum.join(key_path, "."), message)]}
    end
  end

  # The environment holds text; one that is not a whole number is refused as a file's
  # value of the wrong type is, naming the variable.
  defp env_value(acc, var, {:integer, key_path}, value) do
    case Integer.parse(String.trim(value)) do
      {number, ""} -> env_value(acc, var, key_path, number)
      _other -> env_value(acc, var, key_path, value)
    end
  end

  defp env_value(acc, var, key_path, value) do
    spec = Schema.at(key_path)

    if ok_type?(value, spec.type) do
      %{
        acc
        | values: put_path(acc.values, key_path, value),
          entries: acc.entries ++ [%{leaf(key_path, value, nil) | ignored: nil} |> Map.merge(%{layer: :env, source: var})]
      }
    else
      message =
        "#{var} sets #{Enum.join(key_path, ".")}, which must be #{Schema.describe_type(spec.type)}, " <>
          "not #{show(value)}#{Schema.hint(key_path)}"

      %{acc | errors: acc.errors ++ [issue(:error, var, nil, Enum.join(key_path, "."), message)]}
    end
  end

  # -- merging --------------------------------------------------------------------

  @doc """
  RFC 7396: a map patch merges key by key into a map, `nil` removes a key, and
  anything else replaces what was there.
  """
  @spec merge(term(), term()) :: term()
  def merge(target, patch) when is_map(patch) do
    target = if is_map(target), do: target, else: %{}

    Enum.reduce(patch, target, fn
      {key, nil}, acc -> Map.delete(acc, key)
      {key, value}, acc -> Map.put(acc, key, merge(Map.get(acc, key), value))
    end)
  end

  def merge(_target, patch), do: patch

  defp record(entry, ladder), do: Map.update(ladder, entry.path, [entry], &(&1 ++ [entry]))

  defp put_path(map, [key], value), do: Map.put(map, key, value)

  defp put_path(map, [key | rest], value) do
    inner = if is_map(map[key]), do: map[key], else: %{}
    Map.put(map, key, put_path(inner, rest, value))
  end

  # -- unset {env:VAR} ------------------------------------------------------------

  # What is still unset once every layer has spoken: the provider or server it belongs
  # to is refused, and anywhere else the load is.
  defp unresolved(%Result{} = result) do
    result.values
    |> unset_paths([])
    |> Enum.reduce(result, fn {key_path, var, raw}, acc ->
      source = source_of(acc.ladder, key_path)
      shown = Enum.join(key_path, ".")
      said = "#{shown} reads #{raw}, and #{var} is not set"

      case key_path do
        [key] when key in ["api_key", "base_url"] ->
          refuse(acc, :session, nil, source, shown, "#{said}; the session-wide provider is refused until it is")

        ["providers", name | _] ->
          refuse(acc, :providers, name, source, shown, "#{said}; the provider #{name} is refused until it is")

        ["mcp", name | _] ->
          refuse(acc, :mcp, name, source, shown, "#{said}; the MCP server #{name} is not started until it is")

        _ ->
          %{acc | errors: acc.errors ++ [issue(:error, source, nil, shown, "#{said}. Set it, or write the value in")]}
      end
    end)
  end

  # A server runs from exactly one of `command` and `url`. Checked on the merged value,
  # since one layer may name the server and another say how to reach it.
  defp servers(%Result{} = result) do
    case result.values["mcp"] do
      servers when is_map(servers) -> servers |> Enum.sort() |> Enum.reduce(result, &server/2)
      _ -> result
    end
  end

  defp server({name, entry}, result) do
    source = source_of_any(result.ladder, ["mcp", name])
    shown = "mcp.#{name}"

    case {Map.has_key?(entry, "command"), Map.has_key?(entry, "url")} do
      {true, true} -> refuse(result, :mcp, name, source, shown, "#{shown} has both a command and a url; keep the one it is")
      {false, false} -> refuse(result, :mcp, name, source, shown, "#{shown} has neither a command nor a url, and is not started")
      _one -> result
    end
  end

  # A type with no endpoint of its own (`azure_openai`) is where its `base_url` says, and
  # without one the provider is refused, as one whose key is not set is, rather than sent
  # nowhere. Checked on the merged value, like a server, since one layer may name the type
  # and another the URL.
  defp endpoints(%Result{values: values} = result) do
    result =
      if nowhere?(values["provider"], values["base_url"]) do
        source = source_of_any(result.ladder, ["provider"])
        why = nowhere("provider is #{values["provider"]}", "base_url")
        refuse(result, :session, nil, source, "provider", why)
      else
        result
      end

    case values["providers"] do
      providers when is_map(providers) ->
        providers |> Enum.sort() |> Enum.reduce(result, &endpoint/2)

      _ ->
        result
    end
  end

  defp endpoint({name, %{} = entry}, result) do
    if nowhere?(entry["type"], entry["base_url"]) do
      shown = "providers.#{name}"
      source = source_of_any(result.ladder, ["providers", name])
      why = nowhere("#{shown} is #{entry["type"]}", "#{shown}.base_url")
      refuse(result, :providers, name, source, shown, why)
    else
      result
    end
  end

  defp endpoint(_entry, result), do: result

  defp nowhere?(type, base_url), do: ProviderType.needs_base_url?(type) and base_url in [nil, ""]

  defp nowhere(said, key),
    do:
      "#{said}, which is wherever its base_url says, and #{key} is not set; it is refused until it is, " <>
        "as your resource's URL: https://<resource>.openai.azure.com"

  # A price is both halves. Checked on the merged value, like a server, since one layer
  # may give the input price and another the output price.
  defp prices(%Result{} = result) do
    case get_in(result.values, ["models", "prices"]) do
      prices when is_map(prices) -> prices |> Enum.sort() |> Enum.reduce(result, &price/2)
      _ -> result
    end
  end

  defp price({model, entry}, result) do
    case Enum.reject(["input", "output"], &is_number(entry[&1])) do
      [] ->
        result

      missing ->
        shown = "models.prices.#{model}"
        source = source_of_any(result.ladder, ["models", "prices", model])
        message = "#{shown} has no #{Enum.join(missing, " or ")} price, so it prices nothing; give it both"
        %{result | warnings: result.warnings ++ [issue(:warning, source, nil, shown, message)]}
    end
  end

  defp source_of_any(ladder, prefix) do
    ladder
    |> Enum.filter(fn {path, _entries} -> List.starts_with?(path, prefix) end)
    |> Enum.flat_map(&elem(&1, 1))
    |> Enum.reject(& &1.ignored)
    |> List.last()
    |> case do
      %{source: source} -> source
      nil -> nil
    end
  end

  defp refuse(result, :session, _name, source, shown, message) do
    result = %{result | refusals: result.refusals ++ [issue(:refusal, source, nil, shown, message)]}
    if result.refused.session, do: result, else: put_in(result.refused.session, message)
  end

  defp refuse(result, kind, name, source, shown, message) do
    result = %{result | refusals: result.refusals ++ [issue(:refusal, source, nil, shown, message)]}
    update_in(result.refused[kind], &Map.put_new(&1, name, message))
  end

  defp unset_paths({:unset_env, var, raw}, key_path), do: [{key_path, var, raw}]

  defp unset_paths(map, key_path) when is_map(map),
    do: Enum.flat_map(Enum.sort(map), fn {key, value} -> unset_paths(value, key_path ++ [key]) end)

  defp unset_paths(list, key_path) when is_list(list),
    do: Enum.flat_map(list, &unset_paths(&1, key_path))

  defp unset_paths(_value, _key_path), do: []

  defp source_of(ladder, key_path) do
    case ladder |> Map.get(key_path, []) |> Enum.reject(& &1.ignored) |> List.last() do
      %{source: source} -> source
      nil -> nil
    end
  end

  @doc """
  Replace every `{env:VAR}` in a string with its value, or return
  `{:unset_env, var, string}` when a variable it names is not set. Anything that is not
  a string is itself.
  """
  @spec interpolate(term()) :: term()
  def interpolate(value) when is_binary(value) do
    case @env_reference |> Regex.scan(value) |> Enum.find(fn [_, var] -> System.get_env(var) in [nil, ""] end) do
      [_match, var] -> {:unset_env, var, value}
      nil -> Regex.replace(@env_reference, value, fn _match, var -> System.get_env(var) end)
    end
  end

  def interpolate(value), do: value

  # -- helpers --------------------------------------------------------------------

  defp stringify_keys(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), stringify_keys(value)} end)

  defp stringify_keys(list) when is_list(list), do: Enum.map(list, &stringify_keys/1)
  defp stringify_keys(other), do: other

  defp issue(level, source, line, key, message),
    do: %Issue{level: level, source: source, line: line, key: key, message: message}

  defp kind(list) when is_list(list), do: "a list"
  defp kind(value) when is_binary(value), do: "a single string"
  defp kind(_value), do: "a single value"

  @doc false
  @spec show(term()) :: String.t()
  def show({:unset_env, _var, raw}), do: inspect(raw)
  def show(value) when is_binary(value), do: inspect(value)
  def show(value) when is_map(value), do: "a map"
  def show(value) when is_list(value), do: "a list"
  def show(value), do: inspect(value)

  # The line a key is on, found in the text by indentation — close enough to point a
  # person at it, and `nil` when it is written inline (`models: {default: x}` points at
  # `models`).
  @spec line_of(String.t() | nil, [String.t()]) :: pos_integer() | nil
  defp line_of(nil, _key_path), do: nil

  defp line_of(text, key_path) do
    lines = text |> String.split("\n") |> Enum.with_index(1)
    find_line(lines, key_path, -1, nil)
  end

  # The lines under the parent are those until one indented no deeper than it; its
  # children are the ones at the first indentation found there.
  defp find_line(_lines, [], _indent, found), do: found

  defp find_line(lines, [key | rest], parent_indent, found) do
    pattern = ~r/^\s*(?:"#{Regex.escape(key)}"|'#{Regex.escape(key)}'|#{Regex.escape(key)})\s*:/
    block = Enum.take_while(lines, fn {line, _n} -> not content?(line) or indent(line) > parent_indent end)

    child_indent =
      case Enum.find(block, fn {line, _n} -> content?(line) end) do
        {line, _n} -> indent(line)
        nil -> nil
      end

    case Enum.find(block, fn {line, _n} -> content?(line) and indent(line) == child_indent and line =~ pattern end) do
      nil ->
        found

      {line, n} ->
        after_line = Enum.drop_while(lines, fn {_line, m} -> m <= n end)
        find_line(after_line, rest, indent(line), n)
    end
  end

  defp content?(line) do
    trimmed = String.trim(line)
    trimmed != "" and not String.starts_with?(trimmed, "#")
  end

  defp indent(line), do: String.length(line) - String.length(String.trim_leading(line))
end
