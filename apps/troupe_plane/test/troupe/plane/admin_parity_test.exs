defmodule Troupe.Plane.AdminParityTest do
  @moduledoc """
  Three surfaces, one context, and a test that keeps it that way.

  The panel, the admin JSON-RPC and the admin MCP server are supposed to be three
  renderings of `Troupe.Plane.Admin`. Left to care alone that lasts about a release:
  somebody adds a button, the JSON-RPC method never appears, and a client that is not a
  browser finds out months later that the thing it needs is only in one.

  So it is enumerated. Every public function of the context must have a method and a tool;
  every method must name a function that exists; and the panel must call nothing else.

  The MCP half checks something the other three do not need: that every method carries the
  prose and the types a caller with no documentation depends on. A model has the tool
  description and nothing else, so an argument with no description is a defect in the
  interface rather than in its documentation.
  """

  use ExUnit.Case, async: true

  alias Troupe.Plane.{Admin, GitHub, News, Principals, Triggers}
  alias Troupe.Plane.Admin.API
  alias Troupe.Plane.Admin.API.{Argument, Method}
  alias Troupe.Plane.Admin.MCP
  alias Troupe.Plane.Admin.NotificationChannels

  # Not administrative actions: these work out *who is asking* rather than doing anything
  # on their behalf. Listed one by one rather than filtered by a naming rule, because a
  # rule would silently exempt whatever a future name happened to match.
  @not_actions [actor_for: 1, actor_for_subject: 1, admin?: 1]

  describe "every action has three surfaces" do
    test "each context function has an admin API method" do
      covered = API.methods() |> Map.values() |> Enum.map(& &1.function) |> MapSet.new()
      missing = MapSet.difference(MapSet.new(action_names()), covered)

      assert MapSet.size(missing) == 0, """
      These are in Troupe.Plane.Admin with no admin API method:

        #{Enum.join(MapSet.to_list(missing), "\n  ")}

      Add them to Troupe.Plane.Admin.API, or the panel will be able to do something no
      other client can.
      """
    end

    test "no method names a function the context does not have" do
      actions = MapSet.new(action_names())

      for {method, %Method{} = declared} <- API.methods() do
        arity = length(declared.arguments) + 1

        assert MapSet.member?(actions, declared.function),
               "#{method} names Admin.#{declared.function}/#{arity}, which does not exist"

        assert function_exported?(Admin, declared.function, arity),
               "#{method} passes #{length(declared.arguments)} argument(s) to Admin.#{declared.function}, which takes a different number"
      end
    end
  end

  describe "the role a method declares" do
    # The role is declared for the reference in PROTOCOL.md and checked nowhere at run time;
    # the handler's own check is the authority. So the declaration is held to the handler:
    # a method whose handler reaches `require_platform_admin` and never `require_admin` is a
    # platform admin's, and every other one answers a team admin too (for their teams).
    test "each method's role is the one its handler checks" do
      reached = role_checks()

      for {name, %Method{function: function, role: role}} <- API.methods() do
        checks = Map.fetch!(reached, function)

        expected =
          if :require_platform_admin in checks and :require_admin not in checks,
            do: :platform_admin,
            else: :admin

        assert role == expected, """
        #{name} declares role #{inspect(role)}, and Admin.#{function} checks #{inspect(MapSet.to_list(checks))}:
        declare role: #{inspect(expected)}.
        """
      end
    end
  end

  describe "the MCP surface" do
    test "every method is a tool, and every tool is a method" do
      tools = MapSet.new(MCP.tools(), & &1["name"])
      methods = MapSet.new(Map.keys(API.methods()), &MCP.tool_name/1)

      assert MapSet.equal?(tools, methods), """
      The MCP tool list and the admin methods have come apart:

        only tools:   #{inspect(MapSet.to_list(MapSet.difference(tools, methods)))}
        only methods: #{inspect(MapSet.to_list(MapSet.difference(methods, tools)))}
      """
    end

    test "a tool name maps back to the method it came from" do
      for {name, _declared} <- API.methods() do
        assert MCP.method_for(MCP.tool_name(name)) == name,
               "#{name} does not survive the round trip through an MCP tool name"
      end
    end

    test "every method says what it does, and every argument says what it is" do
      for {name, %Method{} = declared} <- API.methods() do
        refute declared.summary in [nil, ""], "#{name} has no summary"

        assert String.ends_with?(declared.summary, "."),
               "#{name}'s summary is not a sentence; it is read aloud by a model"

        for argument <- declared.arguments do
          refute argument.description in [nil, ""],
                 "#{name}'s #{argument.name} has no description"

          for property <- argument.properties || [] do
            refute property.description in [nil, ""],
                   "#{name}'s #{argument.name}.#{property.name} has no description"
          end
        end
      end
    end

    test "a destructive method names an argument to confirm, and it exists" do
      for {name, %Method{risk: :destructive} = declared} <- API.methods() do
        assert declared.confirm,
               "#{name} is destructive but names nothing to confirm; there would be no guard on it"

        assert declared.confirm in Method.argument_names(declared),
               "#{name} asks to confirm #{declared.confirm}, which is not one of its arguments"
      end
    end

    test "a schema refuses a field the method does not have" do
      # The failure this prevents: `budget` where the field is `budget_micros`, accepted,
      # changing nothing, and reported as a success.
      schema = Enum.find(MCP.tools(), &(&1["name"] == "admin_team_update"))["inputSchema"]

      assert schema["additionalProperties"] == false
      assert "name" in schema["required"]
      assert schema["properties"]["attrs"]["properties"]["budget_micros"]
    end
  end

  describe "each schema is what its handler reads" do
    # The schema is the whole of what a model knows, and it drifted from the handlers with
    # nothing noticing: `admin.trigger.put` declared `kind`, `schedule` and `prompt` while
    # `put` read `source`, `prompt_template` and `principal`, so a model that did as it was
    # told made nothing that worked. Each object a method takes is held to the keys its
    # handler reads, asked of the handler.
    test "every object a method takes declares what its handler reads" do
      reads = reads()

      for {name, %Method{} = method} <- API.methods(),
          %Argument{type: :object, properties: [_ | _]} = argument <- method.arguments,
          # Read by `API` itself, from this same declaration.
          argument.name != "filter" do
        declared = Enum.map(argument.properties, & &1.name)

        case Map.fetch(reads, {name, argument.name}) do
          {:ok, keys} ->
            assert Enum.sort(declared) == Enum.sort(keys), """
            #{name}'s #{argument.name} and its handler have come apart:

              declared and not read: #{inspect(declared -- keys)}
              read and not declared: #{inspect(keys -- declared)}
            """

          :error ->
            flunk("""
            #{name}'s #{argument.name} declares properties, and this test does not know
            what its handler reads: add it to reads/0.
            """)
        end
      end
    end

    test "a trigger's terms are the ones session.create checks" do
      [%Argument{properties: properties}] = API.method("admin.trigger.put").arguments
      terms = Enum.find(properties, &(&1.name == "terms"))

      assert Enum.sort(Enum.map(terms.properties, & &1.name)) == Enum.sort(Triggers.term_keys())
    end
  end

  # What each handler reads, asked of the handler. Each keeps the list of keys it takes;
  # the team and host handlers used to hand what they were sent to a changeset that casts
  # the whole row, which was a bound rather than a list.
  defp reads do
    %{
      {"admin.trigger.put", "trigger"} => ["team", "signature" | Triggers.put_keys()],
      {"admin.profile.put", "profile"} => Admin.profile_keys(),
      {"admin.profile.preview", "profile"} => Admin.profile_keys(),
      {"admin.principal.create", "principal"} => Principals.create_keys(),
      {"admin.team.update", "attrs"} => Admin.team_keys(),
      {"admin.team.enable", "attrs"} => ["name" | Admin.team_keys()],
      {"admin.host.register", "host"} => Admin.host_keys(),
      {"admin.clients.put", "policy"} => Admin.client_policy_keys(),
      {"admin.github.put", "app"} => GitHub.keys(),
      {"admin.news.put", "attrs"} => News.fields(),
      {"admin.notification.channel.put", "channel"} => NotificationChannels.put_keys()
    }
  end

  describe "what the context will not do" do
    test "nothing returns session content" do
      # A function whose name suggests it reads a session's events would be one that
      # could be made to. There is no such function, and this is what keeps it that way.
      forbidden = ~w(events replay log content read subscribe)

      for {name, _arity} <- action_names_with_arity(),
          word <- forbidden do
        refute String.contains?(Atom.to_string(name), word),
               """
               Troupe.Plane.Admin.#{name} looks like it reads session content.

               No admin role grants access to what a session said; reading it requires
               being on the session's ACL. If this function is innocent, it needs a name
               that says so.
               """
      end
    end

    test "membership has no setter" do
      for {name, _arity} <- action_names_with_arity() do
        refute Atom.to_string(name) =~ ~r/member/,
               """
               Troupe.Plane.Admin.#{name} looks like it edits membership.

               Membership comes from the identity provider. A way to change it here would
               be a second source of truth for who is in a team.
               """
      end
    end
  end

  # For each function of the context, the role checks it reaches: its own body and, through
  # them, every function of the module it calls, read from the source.
  defp role_checks do
    {:ok, ast} =
      "../../../lib/troupe/plane/admin.ex" |> Path.expand(__DIR__) |> File.read!() |> Code.string_to_quoted()

    {_, bodies} = Macro.prewalk(ast, %{}, &collect_def/2)
    calls = Map.new(bodies, fn {name, clauses} -> {name, local_calls(clauses)} end)

    Map.new(calls, fn {name, _} ->
      reached = reach([name], calls, MapSet.new())
      {name, MapSet.intersection(reached, MapSet.new([:require_platform_admin, :require_admin]))}
    end)
  end

  defp collect_def({kind, _, [head | body]} = node, acc) when kind in [:def, :defp] do
    name =
      case head do
        {:when, _, [{name, _, _} | _]} -> name
        {name, _, _} -> name
      end

    {node, Map.update(acc, name, [body], &[body | &1])}
  end

  defp collect_def(node, acc), do: {node, acc}

  defp local_calls(clauses) do
    {_, found} =
      Macro.prewalk(clauses, MapSet.new(), fn
        {name, _, args} = node, acc when is_atom(name) and is_list(args) ->
          {node, MapSet.put(acc, name)}

        node, acc ->
          {node, acc}
      end)

    found
  end

  defp reach([], _calls, seen), do: seen

  defp reach([name | rest], calls, seen) do
    if MapSet.member?(seen, name) do
      reach(rest, calls, seen)
    else
      reach(MapSet.to_list(Map.get(calls, name, MapSet.new())) ++ rest, calls, MapSet.put(seen, name))
    end
  end

  defp action_names, do: Enum.map(action_names_with_arity(), &elem(&1, 0))

  defp action_names_with_arity do
    Admin.__info__(:functions)
    |> Enum.reject(fn {name, arity} = function ->
      function in @not_actions or name |> Atom.to_string() |> String.starts_with?("_") or
        arity == 0
    end)
    |> Enum.uniq_by(&elem(&1, 0))
  end
end
