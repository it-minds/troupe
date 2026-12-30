defmodule Troupe.Protocol.BundleTest do
  use ExUnit.Case, async: true

  alias Troupe.MCP.Server
  alias Troupe.Protocol.Bundle

  @skill_md """
  ---
  name: review-checklist
  description: How we review a pull request
  ---
  Read the diff twice. The second time, read only the tests.
  """

  @reviewer """
  ---
  description: Reviews a change.
  mode: primary
  skills: [review-checklist]
  permissions:
    shell: deny
  ---
  You review code. Report what is wrong and where, and nothing else.
  """

  defp document(overrides \\ %{}) do
    Map.merge(
      %{
        "schema" => 1,
        "agents" => [%{"name" => "reviewer", "definition" => @reviewer}],
        "skills" => [
          %{
            "name" => "review-checklist",
            "description" => "How we review a pull request",
            "files" => %{"SKILL.md" => @skill_md, "checklist.md" => "- tests first\n"}
          }
        ],
        "mcp_servers" => [
          %{
            "name" => "jira",
            "url" => "https://mcp.jira.example/mcp",
            "credential_ref" => "JIRA_MCP_TOKEN",
            "permission" => "auto",
            "tools" => ["search_issues"]
          }
        ]
      },
      overrides
    )
  end

  describe "schema 1" do
    test "a well-formed document parses, and the summary names what it carries" do
      assert {:ok, bundle} = Bundle.validate(document())

      assert [%{name: "reviewer", parsed: %{mode: :primary, skills: ["review-checklist"]}}] =
               bundle.agents

      assert [%{name: "review-checklist"}] = bundle.skills
      assert [%{name: "jira", permission: :auto, tools: ["search_issues"]}] = bundle.mcp_servers

      assert Bundle.summary(bundle) == %{
               "schema" => 1,
               "agents" => ["reviewer"],
               "skills" => ["review-checklist"],
               "mcp_servers" => ["jira"],
               "acp_agents" => []
             }
    end

    test "an agent may not list a skill the bundle lacks" do
      doc = document(%{"skills" => []})
      assert {:error, [message]} = Bundle.validate(doc)
      assert message =~ "review-checklist"
    end

    test "a built-in name needs override: true" do
      build = %{"name" => "build", "definition" => "You build."}
      doc = document(%{"agents" => [build], "skills" => []})

      assert {:error, [message]} = Bundle.validate(doc, builtin_agents: ["build"])
      assert message =~ "override"

      overriding = %{build | "definition" => "---\noverride: true\n---\nYou build."}

      assert {:ok, _} =
               Bundle.validate(document(%{"agents" => [overriding], "skills" => []}),
                 builtin_agents: ["build"]
               )
    end

    test "a skill's agents is read as all, a list of names, or nothing said" do
      opened = fn agents ->
        doc =
          document(%{
            "skills" => [
              %{
                "name" => "review-checklist",
                "agents" => agents,
                "files" => %{"SKILL.md" => @skill_md}
              }
            ]
          })

        Bundle.validate(doc, known_agents: ["build", "plan"])
      end

      assert {:ok, %{skills: [%{agents: :all}]} = bundle} = opened.("all")
      assert Bundle.definitions(bundle)["skills"]["review-checklist"]["agents"] == "all"

      assert {:ok, %{skills: [%{agents: ["build", "reviewer"]}]} = bundle} =
               opened.(["build", "reviewer", "build"])

      assert Bundle.definitions(bundle)["skills"]["review-checklist"]["agents"] ==
               ["build", "reviewer"]

      assert {:ok, %{skills: [%{agents: nil}]} = bundle} = opened.(nil)
      refute Map.has_key?(Bundle.definitions(bundle)["skills"]["review-checklist"], "agents")

      for bad <- ["every", ["Build"], [1], %{"build" => true}] do
        assert {:error, [message]} = opened.(bad), inspect(bad)
        assert message =~ "skill review-checklist: agents is \"all\" or a list of agent names"
      end
    end

    test "a draft's skill may be opened only to agents the bundle has or Troupe ships" do
      doc =
        document(%{
          "skills" => [
            %{
              "name" => "review-checklist",
              "agents" => ["build", "reviewer", "biuld"],
              "files" => %{"SKILL.md" => @skill_md}
            }
          ]
        })

      assert {:error, [message]} = Bundle.validate(doc, known_agents: ["build"])
      assert message =~ "skill review-checklist"
      assert message =~ "biuld"
      refute message =~ "reviewer"

      # A version read again, where the built-ins are not given, is not held to the names.
      assert {:ok, _} = Bundle.validate(doc)
    end

    test "an agent loads a skill its own skills opens, or one the skill opens to it" do
      skill = %{name: "review-checklist", agents: nil}

      assert Bundle.loads?("build", :all, skill)
      assert Bundle.loads?("build", ["review-checklist"], skill)
      refute Bundle.loads?("build", [], skill)
      refute Bundle.loads?("build", nil, skill)

      assert Bundle.loads?("build", [], %{skill | agents: :all})
      assert Bundle.loads?("build", [], %{skill | agents: ["plan", "build"]})
      refute Bundle.loads?("build", [], %{skill | agents: ["plan"]})
    end

    test "a materialised bundle's skills carry the agents its document opens them to" do
      dir = Path.join(System.tmp_dir!(), "troupe-bundle-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(dir) end)

      content =
        document(%{
          "skills" => [
            %{"name" => "review-checklist", "files" => %{"SKILL.md" => @skill_md}},
            %{"name" => "house-style", "agents" => "all", "files" => %{"SKILL.md" => "Write."}},
            %{"name" => "for-build", "agents" => ["build"], "files" => %{"SKILL.md" => "B."}}
          ]
        })

      {:ok, bundle} = Bundle.validate(content)
      assert :ok = Bundle.materialize(bundle, content, dir)

      assert [
               %{name: "for-build", agents: ["build"]},
               %{name: "house-style", agents: :all},
               %{name: "review-checklist"} = says_nothing
             ] = Bundle.list_skills(dir)

      refute Map.has_key?(says_nothing, :agents)
    end

    test "a skill needs a SKILL.md, relative file names, and a matching name" do
      no_manifest = %{"name" => "x", "files" => %{"notes.md" => "…"}}

      assert {:error, [m1]} =
               Bundle.validate(document(%{"agents" => [], "skills" => [no_manifest]}))

      assert m1 =~ "SKILL.md"

      escaping = %{"name" => "x", "files" => %{"SKILL.md" => "hi", "../etc/passwd" => "…"}}
      assert {:error, [m2]} = Bundle.validate(document(%{"agents" => [], "skills" => [escaping]}))
      assert m2 =~ "relative"

      wrong_name = %{"name" => "x", "files" => %{"SKILL.md" => "---\nname: y\n---\nhi"}}

      assert {:error, [m3]} =
               Bundle.validate(document(%{"agents" => [], "skills" => [wrong_name]}))

      assert m3 =~ "says its name"
    end

    test "a skill's requires is a list of program names, or the publish is refused" do
      needs = fn requires ->
        %{"name" => "x", "files" => %{"SKILL.md" => "---\nrequires: #{requires}\n---\nhi"}}
      end

      assert {:ok, _bundle} =
               Bundle.validate(
                 document(%{"agents" => [], "skills" => [needs.("[python3, zip]")]})
               )

      for bad <- ["python3", "[\"python 3\"]", "[/usr/bin/zip]", "[Python3]", "[3, zip]"] do
        assert {:error, [message]} =
                 Bundle.validate(document(%{"agents" => [], "skills" => [needs.(bad)]})),
               bad

        assert message =~ "skill x: requires is a list of program names"
      end
    end

    test "a skill's requires reads the programs, and apart what is not one" do
      assert Bundle.skill_requires("---\nrequires: [python3, zip, python3, g++, x.y_z]\n---\n") ==
               {["python3", "zip", "g++", "x.y_z"], []}

      assert Bundle.skill_requires("---\nrequires: [python3, \"a b\"]\n---\n") ==
               {["python3"], ["a b"]}

      assert Bundle.skill_requires("---\nrequires: zip\n---\n") == {[], ["zip"]}
      assert Bundle.skill_requires("---\nrequires:\n---\n") == {[], []}
      assert Bundle.skill_requires("---\nname: x\n---\n") == {[], []}
      assert Bundle.skill_requires("no frontmatter") == {[], []}
    end

    test "an MCP server must be https, inside egress, and reference a credential by name" do
      plain = %{"name" => "a", "url" => "http://mcp.example/mcp"}
      assert {:error, [m1]} = Bundle.validate(document(%{"mcp_servers" => [plain]}))
      assert m1 =~ "plain http"

      internal = %{"name" => "a", "url" => "http://mcp.troupe-system.svc:8080/mcp"}
      assert {:ok, _} = Bundle.validate(document(%{"mcp_servers" => [internal]}))

      outside = %{"name" => "a", "url" => "https://mcp.example/mcp"}

      assert {:error, [m2]} =
               Bundle.validate(document(%{"mcp_servers" => [outside]}),
                 egress_allowed?: fn host -> host != "mcp.example" end
               )

      assert m2 =~ "cluster policy"

      leaked = %{
        "name" => "a",
        "url" => "https://mcp.example/mcp",
        "credential_ref" => "sk-live-0123456789abcdef"
      }

      assert {:error, [m3]} = Bundle.validate(document(%{"mcp_servers" => [leaked]}))
      assert m3 =~ "does not go in a bundle"
    end

    test "names are unique per kind and unknown keys are refused" do
      twice = [
        %{"name" => "a", "url" => "https://x.example/"},
        %{"name" => "a", "url" => "https://y.example/"}
      ]

      assert {:error, [m]} = Bundle.validate(document(%{"mcp_servers" => twice}))
      assert m =~ "duplicate"

      assert {:error, [m2]} = Bundle.validate(document(%{"extra" => 1}))
      assert m2 =~ "unknown keys"
    end

    test "any entry may say override, and it is true or false" do
      server = %{"name" => "jira", "url" => "https://jira.example/mcp", "override" => true}
      assert {:ok, _parsed} = Bundle.validate(document(%{"mcp_servers" => [server]}))

      for {kind, entry} <- [
            {"mcp_servers", %{server | "override" => "yes"}},
            {"acp_agents", %{"name" => "gemini", "command" => "gemini", "override" => 1}},
            {"agents", %{"name" => "reviewer", "definition" => @reviewer, "override" => "true"}}
          ] do
        assert {:error, [message]} = Bundle.validate(document(%{kind => [entry]})), kind
        assert message =~ "override is true or false"
      end
    end
  end

  defp about_server(about, tools \\ ["search_issues", "get_issue"]) do
    %{
      "name" => "jira",
      "url" => "https://mcp.jira.example/mcp",
      "tools" => tools,
      "about" => about
    }
  end

  describe "about, the author's words for a reader" do
    test "a profile's sentence and a server's subtitle and tool lines are kept as written" do
      doc =
        document(%{
          "about" => %{"summary" => "  Reviews pull requests against the house checklist. "},
          "mcp_servers" => [
            about_server(%{
              "summary" => "The team's issue tracker",
              "tools" => %{"search_issues" => "Finds issues by their words"}
            })
          ]
        })

      assert {:ok, bundle} = Bundle.validate(doc)
      assert bundle.about == %{summary: "Reviews pull requests against the house checklist."}

      assert [%{about: %{summary: "The team's issue tracker", tools: tools}}] = bundle.mcp_servers
      assert tools == %{"search_issues" => "Finds issues by their words"}

      # The preview compares a server's about field by field, as it does its other settings.
      assert Bundle.definitions(bundle)["mcp_servers"]["jira"]["about"].summary ==
               "The team's issue tracker"

      # A worker is handed no word of it.
      refute Map.has_key?(hd(Bundle.mcp_server_configs(bundle)), "about")
    end

    test "a document without it reads as before" do
      assert {:ok, %{about: nil, mcp_servers: [%{about: nil}]}} = Bundle.validate(document())
    end

    test "too long is refused with its length and the most it may be" do
      long = String.duplicate("a", 201)
      assert {:error, [m]} = Bundle.validate(document(%{"about" => %{"summary" => long}}))
      assert m == "about: summary is 201 characters; the most it may be is 200"

      line = String.duplicate("b", 121)

      servers = fn about -> document(%{"mcp_servers" => [about_server(about)]}) end

      assert {:error, [m1]} = Bundle.validate(servers.(%{"summary" => line}))
      assert m1 == "mcp server jira: about.summary is 121 characters; the most it may be is 120"

      # Every tool's line is checked, so one publish names each that is too long.
      too_long = %{"get_issue" => line, "search_issues" => line}
      assert {:error, [m2, m3]} = Bundle.validate(servers.(%{"tools" => too_long}))

      assert m2 ==
               "mcp server jira: about.tools.get_issue is 121 characters; the most it may be is 120"

      assert m3 =~ "about.tools.search_issues is 121 characters"

      assert {:ok, _} =
               Bundle.validate(
                 document(%{
                   "mcp_servers" => [about_server(%{"summary" => String.duplicate("é", 120)})]
                 })
               )
    end

    test "a tool its allowlist does not carry is refused by name; a server with all takes any" do
      about = %{"tools" => %{"get_issue" => "Reads one issue", "delete_issue" => "Deletes one"}}

      assert {:error, [m]} = Bundle.validate(document(%{"mcp_servers" => [about_server(about)]}))
      assert m == "mcp server jira: about.tools names delete_issue, which its tools do not carry"

      assert {:ok, %{mcp_servers: [%{about: %{summary: nil, tools: tools}}]}} =
               Bundle.validate(document(%{"mcp_servers" => [about_server(about, "all")]}))

      assert map_size(tools) == 2
    end

    test "unknown keys, a missing sentence and a value that is not text are refused" do
      for {doc, message} <- [
            {%{"about" => %{"summary" => "Fine.", "title" => "x"}}, "about: unknown keys: title"},
            {%{"about" => %{}},
             "about: summary is the sentence under the profile's name; say one"},
            {%{"about" => "Reviews."}, "about is an object with a summary, not \"Reviews.\""},
            {%{"about" => %{"summary" => " "}}, "about: summary cannot be empty"},
            {%{"mcp_servers" => [about_server(%{"icon" => "x"})]},
             "mcp server jira: about: unknown keys: icon"},
            {%{"mcp_servers" => [about_server(%{"tools" => ["get_issue"]})]},
             "mcp server jira: about.tools is an object of a line per tool name, not [\"get_issue\"]"},
            {%{"mcp_servers" => [about_server(%{"summary" => 3})]},
             "mcp server jira: about.summary is text, not 3"}
          ] do
        assert {:error, [^message]} = Bundle.validate(document(doc))
      end
    end
  end

  test "a skill with from is refused by hand, saying where a reference is read" do
    skill = %{"name" => "review", "from" => %{"configMap" => "skill-review"}}

    assert Bundle.validate(%{"schema" => 1, "skills" => [skill]}) ==
             {:error,
              ["skill review: from is read from a ConfigBundle resource only; give its files"]}
  end

  describe "instructions, the base every agent carries" do
    test "a base, empty or not, and nothing else" do
      assert {:ok, %{instructions: %{base: "Cite the ticket.", override: false}}} =
               Bundle.validate(document(%{"instructions" => %{"base" => "Cite the ticket."}}))

      assert {:ok, %{instructions: %{base: "", override: true}}} =
               Bundle.validate(document(%{"instructions" => %{"base" => "", "override" => true}}))

      assert {:ok, %{instructions: nil}} = Bundle.validate(document())

      for {section, message} <- [
            {%{}, "instructions: base is required; an empty one sends none"},
            {%{"base" => "a", "title" => "x"}, "instructions: unknown keys: title"},
            {%{"base" => String.duplicate("a", 8_193)}, "instructions: base is at most 8192 bytes"},
            {%{"base" => "Read {env:X}."},
             "instructions: base cannot hold {env:, which a config file reads as a variable"},
            {%{"base" => "a", "override" => "yes"}, "instructions: override is true or false, not \"yes\""},
            {%{"base" => 3}, "instructions: base is text, not 3"},
            {"Cite.", "instructions is an object with a base, not \"Cite.\""}
          ] do
        assert Bundle.validate(document(%{"instructions" => section})) == {:error, [message]}
      end
    end

    @tag :tmp_dir
    test "a materialised bundle gives its base back", %{tmp_dir: dir} do
      for {section, expected} <- [
            {%{"base" => "Cite the ticket."}, "Cite the ticket."},
            {%{"base" => ""}, ""},
            {nil, nil}
          ] do
        content = if section, do: document(%{"instructions" => section}), else: document()
        {:ok, bundle} = Bundle.validate(content)
        to = Path.join(dir, "v#{System.unique_integer([:positive])}")
        assert :ok = Bundle.materialize(bundle, content, to)
        assert Bundle.base_instructions(to) == expected
      end

      assert Bundle.base_instructions(nil) == nil
    end
  end

  describe "schema 0" do
    test "a legacy document is its mcp_servers and nothing else" do
      legacy = %{
        "agents" => ["build"],
        "mcp_servers" => [%{"name" => "n", "url" => "https://n.example/"}]
      }

      assert {:ok, %{schema: 0, agents: [], skills: [], mcp_servers: [%{name: "n"}]}} =
               Bundle.validate(legacy)
    end
  end

  describe "a skill's assets" do
    @png <<137, 80, 78, 71, 13, 10, 26, 10, 0, 255>>

    defp with_assets(assets) do
      skill = %{
        "name" => "review",
        "files" => %{"SKILL.md" => "---\nname: review\n---\nHow."},
        "assets" => assets
      }

      %{"schema" => 1, "skills" => [skill]}
    end

    test "are base64, decoded, and no part of the text a skill's limit counts" do
      big = :binary.copy(<<255>>, 600 * 1024)

      assert {:ok, parsed} = Bundle.validate(with_assets(%{"template.docx" => Base.encode64(big)}))
      [skill] = parsed.skills
      assert skill.assets == %{"template.docx" => big}
    end

    test "say what is wrong with them" do
      for {assets, said} <- [
            {"x", "skill review: assets is a map of paths to base64"},
            {%{"logo.png" => "not base64!"}, "skill review: asset logo.png is not base64"},
            {%{"SKILL.md" => "aGk="}, "skill review: SKILL.md is in both files and assets"},
            {%{"../logo.png" => "aGk="}, ~s(skill review: file names must be relative: ["../logo.png"])},
            {%{"a" => "aGk=", "a/b" => "aGk="}, "skill review: a is both a file and a directory"}
          ] do
        assert Bundle.validate(with_assets(assets)) == {:error, [said]}
      end
    end

    test "are written as bytes, listed by size, and compared by size and hash" do
      content = with_assets(%{"assets/logo.png" => Base.encode64(@png)})
      {:ok, bundle} = Bundle.validate(content)
      dir = Path.join(System.tmp_dir!(), "troupe-bundle-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf!(dir) end)
      assert :ok = Bundle.materialize(bundle, content, dir)

      assert File.read!(Path.join(dir, "skills/review/assets/logo.png")) == @png

      assert {:ok, %{files: files, sizes: sizes}} = Bundle.read_skill(dir, "review")
      assert files == ["SKILL.md", "assets/logo.png"]
      assert sizes["assets/logo.png"] == %{bytes: 10, text?: false}
      assert sizes["SKILL.md"].text?

      fields = Bundle.definitions(bundle)["skills"]["review"]
      assert fields["assets"]["assets/logo.png"] =~ ~r/\A10 bytes, sha256:[0-9a-f]{12}\z/
    end

    test "a skill the organisation gave says so once materialised" do
      content =
        with_assets(%{})
        |> update_in(["skills"], fn [skill] -> [Map.put(skill, "given_by", "organisation")] end)

      {:ok, bundle} = Bundle.validate(content)
      dir = Path.join(System.tmp_dir!(), "troupe-bundle-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf!(dir) end)
      assert :ok = Bundle.materialize(bundle, content, dir)

      assert [%{name: "review", given_by: "organisation"}] = Bundle.list_skills(dir)
    end
  end

  test "the hash is over canonical JSON, so key order does not matter" do
    a = %{"schema" => 1, "agents" => [], "skills" => [], "mcp_servers" => []}
    b = %{"mcp_servers" => [], "skills" => [], "agents" => [], "schema" => 1}
    assert Bundle.hash(a) == Bundle.hash(b)
    assert "sha256:" <> _ = Bundle.hash(a)
  end

  test "materialise writes agents and skills once, and reads them back" do
    dir = Path.join(System.tmp_dir!(), "troupe-bundle-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, bundle} = Bundle.validate(document())
    assert :ok = Bundle.materialize(bundle, document(), dir)
    assert File.exists?(Path.join(dir, "agents/reviewer.md"))
    assert File.exists?(Path.join(dir, "skills/review-checklist/checklist.md"))
    assert File.exists?(Path.join(dir, "bundle.json"))

    # A second materialisation of the same hash is a no-op, not an overwrite.
    assert :ok = Bundle.materialize(bundle, document(), dir)

    assert {:ok, %{name: "review-checklist", body: body, files: files}} =
             Bundle.read_skill(dir, "review-checklist")

    assert body =~ "Read the diff twice"
    assert files == ["SKILL.md", "checklist.md"]
    assert {:error, :not_found} = Bundle.read_skill(dir, "../agents")

    assert [%{name: "review-checklist", description: "How we review a pull request"}] =
             Bundle.list_skills(dir)
  end

  # A materialised bundle's skills are found by globbing its directory. On Windows that
  # directory is written with backslashes, which a glob reads as escapes, and a `[` or a
  # `{` in it is read as a wildcard: either way a bundle had no skills (#98).
  for name <- ["bundle[1]", "bundle{a,b}"] do
    test "a bundle directory called #{name}, written with backslashes, lists and reads its skills" do
      base = Path.join(System.tmp_dir!(), "troupe-bundle-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(base) end)
      dir = Path.join(base, unquote(name))

      {:ok, bundle} = Bundle.validate(document())
      assert :ok = Bundle.materialize(bundle, document(), dir)

      # The directory as Windows spells it. A glob reads a backslash as a separator on
      # every host, as `Troupe.Paths` does, so under Linux this is the same directory.
      windows = String.replace(dir, "/", "\\")

      assert {:ok, %{name: "review-checklist", files: ["SKILL.md", "checklist.md"]}} =
               Bundle.read_skill(windows, "review-checklist")

      assert [%{name: "review-checklist", description: "How we review a pull request"}] =
               Bundle.list_skills(windows)
    end
  end

  describe "whose credential an MCP server uses" do
    test "profile is the default, and is what every bundle meant before there was a mode" do
      content = %{
        "schema" => 1,
        "mcp_servers" => [
          %{
            "name" => "jira",
            "url" => "https://mcp.jira.example/mcp",
            "credential_ref" => "JIRA_MCP_TOKEN"
          }
        ]
      }

      assert {:ok, %{mcp_servers: [server]}} = Bundle.validate(content)
      assert server.credential_mode == :profile
      assert server.credential_ref == "JIRA_MCP_TOKEN"
    end

    test "person mode reads credential_ref as a slot, defaulting to the server's name" do
      assert {:ok, %{mcp_servers: [jira, pager]}} =
               Bundle.validate(%{
                 "schema" => 1,
                 "mcp_servers" => [
                   %{
                     "name" => "jira",
                     "url" => "https://mcp.jira.example/mcp",
                     "credential_mode" => "person"
                   },
                   %{
                     "name" => "pager",
                     "url" => "https://mcp.pager.example/mcp",
                     "credential_mode" => "person",
                     "credential_ref" => "on-call"
                   }
                 ]
               })

      assert jira.credential_mode == :person
      assert jira.credential_ref == "jira"
      assert pager.credential_ref == "on-call"
    end

    test "a slot is a name under a person, not an environment variable" do
      assert {:error, [reason]} =
               Bundle.validate(%{
                 "schema" => 1,
                 "mcp_servers" => [
                   %{
                     "name" => "jira",
                     "url" => "https://mcp.jira.example/mcp",
                     "credential_mode" => "person",
                     "credential_ref" => "JIRA_MCP_TOKEN"
                   }
                 ]
               })

      assert reason =~ "is not a slot name"

      # And nothing that could be a path segment separator, because the slot becomes one.
      assert {:error, [escaped]} =
               Bundle.validate(%{
                 "schema" => 1,
                 "mcp_servers" => [
                   %{
                     "name" => "jira",
                     "url" => "https://mcp.jira.example/mcp",
                     "credential_mode" => "person",
                     "credential_ref" => "../other"
                   }
                 ]
               })

      assert escaped =~ "is not a slot name"
    end

    test "a mode that is none of them is refused with every name" do
      assert {:error, [reason]} =
               Bundle.validate(%{
                 "schema" => 1,
                 "mcp_servers" => [
                   %{
                     "name" => "jira",
                     "url" => "https://mcp.jira.example/mcp",
                     "credential_mode" => "whoever"
                   }
                 ]
               })

      assert reason =~ "is not profile, person or client_credentials"
    end
  end

  describe "an MCP server called as the profile's own identity (Decision 747)" do
    test "is marked and nothing more, and reaches the worker so" do
      assert {:ok, parsed} =
               Bundle.validate(%{
                 "schema" => 1,
                 "mcp_servers" => [
                   %{
                     "name" => "jira",
                     "url" => "https://mcp.jira.example/mcp",
                     "credential_mode" => "client_credentials"
                   }
                 ]
               })

      assert [%{credential_mode: :client_credentials, credential_ref: nil}] = parsed.mcp_servers

      assert [%{"credential_mode" => "client_credentials", "credential_ref" => nil}] =
               Bundle.mcp_server_configs(parsed)
    end

    test "with a reference beside it is refused: the profile's identity is the credential" do
      for field <- ["credential_ref", "secret_ref"] do
        assert {:error, [reason]} =
                 Bundle.validate(%{
                   "schema" => 1,
                   "mcp_servers" => [
                     %{
                       "name" => "jira",
                       "url" => "https://mcp.jira.example/mcp",
                       "credential_mode" => "client_credentials",
                       field => "JIRA_TOKEN"
                     }
                   ]
                 })

        assert reason =~ "client_credentials and #{field} together"
      end
    end

    test "told who a turn is for, says so to the worker; unmarked, says nothing" do
      server = %{
        "name" => "chat",
        "url" => "https://chat.example.net/mcp",
        "credential_mode" => "client_credentials"
      }

      assert {:ok, parsed} =
               Bundle.validate(%{
                 "schema" => 1,
                 "mcp_servers" => [
                   Map.put(server, "acting_for", true),
                   Map.put(server, "name", "plain")
                 ]
               })

      assert [%{acting_for: true}, %{acting_for: false}] = parsed.mcp_servers
      assert [told, plain] = Bundle.mcp_server_configs(parsed)
      assert told["acting_for"] == true
      refute Map.has_key?(plain, "acting_for")
      assert Server.from_config(told).acting_for
    end

    test "acting_for on a server not called as the profile is refused, and so is a non-boolean" do
      for mode <- [nil, "profile", "person"] do
        entry =
          %{"name" => "chat", "url" => "https://chat.example.net/mcp", "acting_for" => true}
          |> then(&if(mode, do: Map.put(&1, "credential_mode", mode), else: &1))

        assert {:error, [reason]} = Bundle.validate(%{"schema" => 1, "mcp_servers" => [entry]})
        assert reason =~ "acting_for needs credential_mode client_credentials"
      end

      assert {:error, [reason]} =
               Bundle.validate(%{
                 "schema" => 1,
                 "mcp_servers" => [
                   %{
                     "name" => "chat",
                     "url" => "https://chat.example.net/mcp",
                     "credential_mode" => "client_credentials",
                     "acting_for" => "yes"
                   }
                 ]
               })

      assert reason =~ "acting_for is true or false"
    end
  end

  # Issue #765: a server that is where the organisation keeps files says so, and which of
  # its tools save one; the worker's servers carry it, and the harness names those tools.
  describe "a server where the organisation keeps files" do
    defp docs(fields),
      do: %{
        "schema" => 1,
        "mcp_servers" => [
          Map.merge(%{"name" => "docs", "url" => "https://mcp.docs.example/mcp"}, fields)
        ]
      }

    test "is marked stores: files, with the tools that save one, and reaches the worker so" do
      assert {:ok, parsed} = Bundle.validate(docs(%{"stores" => "files", "files" => ["upload"]}))
      assert [%{stores: :files, files: ["upload"]}] = parsed.mcp_servers

      assert [%{"stores" => "files", "files" => ["upload"]} = config] =
               Bundle.mcp_server_configs(parsed)

      server = Server.from_config(config)
      assert Server.stores_files?(server, "upload")
      refute Server.stores_files?(server, "search")

      assert {:ok, %{mcp_servers: [%{stores: :files, files: :all}]}} =
               Bundle.validate(docs(%{"stores" => "files"}))

      assert {:ok, %{mcp_servers: [%{stores: nil}]} = plain} = Bundle.validate(docs(%{}))
      refute Map.has_key?(hd(Bundle.mcp_server_configs(plain)), "stores")
    end

    test "is told apart only by the word: anything else, or files without it, is refused" do
      assert {:error, [reason]} = Bundle.validate(docs(%{"stores" => "documents"}))
      assert reason =~ "stores is files or unset"

      assert {:error, [reason]} = Bundle.validate(docs(%{"files" => ["upload"]}))
      assert reason =~ "needs stores: files"

      assert {:error, [reason]} =
               Bundle.validate(docs(%{"stores" => "files", "files" => "upload"}))

      assert reason =~ "files is a list"
    end
  end

  # Issue #1311: a server whose tools return text someone outside the session wrote says so,
  # and which of its tools do; the worker's servers carry it.
  describe "a server whose tools return outside text" do
    test "is marked returns: outside_text, with the tools that do, and reaches the worker so" do
      assert {:ok, parsed} =
               Bundle.validate(docs(%{"returns" => "outside_text", "outside_text" => ["search"]}))

      assert [%{returns: :outside_text, outside_text: ["search"]}] = parsed.mcp_servers

      assert [%{"returns" => "outside_text", "outside_text" => ["search"]} = config] =
               Bundle.mcp_server_configs(parsed)

      server = Server.from_config(config)
      assert Server.outside_text?(server, "search")
      refute Server.outside_text?(server, "upload")

      assert {:ok, %{mcp_servers: [%{returns: :outside_text, outside_text: :all}]} = all} =
               Bundle.validate(docs(%{"returns" => "outside_text"}))

      assert all |> Bundle.mcp_server_configs() |> hd() |> Server.from_config() |> Server.outside_text?("any")

      assert {:ok, %{mcp_servers: [%{returns: nil}]} = plain} = Bundle.validate(docs(%{}))
      refute Map.has_key?(hd(Bundle.mcp_server_configs(plain)), "returns")
    end

    test "is told apart only by the word: anything else, or the tools without it, is refused" do
      assert {:error, [reason]} = Bundle.validate(docs(%{"returns" => true}))
      assert reason =~ "returns is outside_text or unset"

      assert {:error, [reason]} = Bundle.validate(docs(%{"outside_text" => ["search"]}))
      assert reason =~ "needs returns: outside_text"

      assert {:error, [reason]} =
               Bundle.validate(docs(%{"returns" => "outside_text", "outside_text" => "search"}))

      assert reason =~ "outside_text is a list"
    end
  end
end
