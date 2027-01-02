defmodule Troupe.Plane.Notifications.Template do
  @moduledoc """
  What a webhook channel instance posts (#1346): a JSON document with placeholders, filled
  from one event.

  ## The rule

  A placeholder is `{{name}}`, one of `placeholders/0` and nothing else, and it stands only
  inside a JSON string: `"text": "{{title}}"` or `"text": "*{{title}}* {{summary}}"`, never
  `"count": {{event}}` and never in a key. It is filled with its value as text, escaped as
  JSON escapes a string, so no value can end the string it is in or add a field: the
  document is parsed, each string filled, and the whole written out again. A value the
  event has not got is the empty string.

  `check/1` holds a template to the rule when it is saved, and says which placeholder broke
  it, or where: on what line one stands outside a string, which name is not a placeholder,
  where the JSON stops being JSON.

  ## What fills them

  The lifecycle of the event, never what a session said (an agent's own post to a channel
  marked for it is the one exception, `Troupe.Plane.Notifications.Content`): `event`; `title` and `summary`,
  one line the plane writes for each event and reason (`words/1`); `link`, where the
  session opens; `team`; `session`, its id, and `session_title` where the plane holds a
  title; `trigger`; `state`; `person`, the display name of the person told; `handle`, what
  they put in for this instance, empty where nothing; `at`.

  ## Presets

  JSON files under the plane's `priv/notification_presets/`, data in the release and not
  code: `troupe` (each placeholder under its own name, the default), `slack`, `teams` and
  `rocketchat`. Each says which vendor format it follows, as of when, and where that is
  documented; an instance names one, or carries a copy of one edited into its own.

  ## Escaping

  Filling escapes a value as JSON always. A chat tool reads more than JSON in a text, so a
  preset may name a second escape, `"escape"` in its file: `slack-mrkdwn` turns `&`, `<`
  and `>` into `&amp;`, `&lt;` and `&gt;`, which Slack reads as markup (`<url|text>` a link,
  `<@id>` a mention), and `rocketchat-markdown` puts a backslash before the characters
  Rocket.Chat's Markdown reads as emphasis, code, a link or a quote. It is applied to every
  value but `handle`, which is how a person asks to be mentioned, and `link`, a URL the
  plane wrote. `troupe` and `teams` name none: their texts are not markup. A template of an
  instance's own is filled with JSON escaping alone.
  """

  alias Troupe.Plane.Notifications.Events

  @placeholders ~w(event title summary link team session session_title trigger state person handle at)
  @presets ~w(troupe slack teams rocketchat)
  @default "troupe"
  @max_bytes 16_384
  @unescaped ~w(handle link)

  @doc "Every placeholder a template may use, in the order a reader would want them."
  @spec placeholders() :: [String.t()]
  def placeholders, do: @placeholders

  @doc "The presets the plane ships, by name, the default first."
  @spec preset_names() :: [String.t()]
  def preset_names, do: @presets

  @doc "The preset an instance that names none uses."
  @spec default_preset() :: String.t()
  def default_preset, do: @default

  @doc "The most bytes a template may be."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc """
  Every preset as `admin.notification.channel.presets` lists it: its name and title, the
  vendor format it follows, the date that format was taken from, where it is documented,
  and its template as text, to be copied into an instance's own and edited.
  """
  @spec presets() :: [map()]
  def presets, do: Enum.map(@presets, &preset/1)

  @doc "One preset, read from its file."
  @spec preset(String.t()) :: map()
  def preset(name) when name in @presets do
    data = preset_file(name)

    %{
      "name" => data["name"],
      "title" => data["title"],
      "follows" => data["follows"],
      "as_of" => data["as_of"],
      "documentation" => data["documentation"],
      "template" => Jason.encode!(data["template"], pretty: true)
    }
  end

  @doc "The escape a preset names for its values (`\"slack-mrkdwn\"`), or `nil` where it names none."
  @spec escape(String.t() | nil) :: String.t() | nil
  def escape(nil), do: nil

  def escape(name) when name in @presets, do: name |> preset_file() |> Map.get("escape")

  def escape(_name), do: nil

  @doc "The template text a preset is, the one for a person who has entered a `handle` where the preset has one."
  @spec preset_text(String.t(), String.t() | nil) :: String.t()
  def preset_text(name, handle \\ nil) do
    data = preset_file(name)

    template =
      if is_binary(handle) and handle != "" and data["template_with_handle"],
        do: data["template_with_handle"],
        else: data["template"]

    Jason.encode!(template, pretty: true)
  end

  defp preset_file(name) do
    :troupe_plane
    |> :code.priv_dir()
    |> Path.join("notification_presets/#{name}.json")
    |> File.read!()
    |> Jason.decode!()
  end

  # -- the rule ---------------------------------------------------------------------------

  @doc """
  Whether `text` is a template: `:ok`, or `{:error, line}` saying which placeholder broke
  the rule, or where.
  """
  @spec check(term()) :: :ok | {:error, String.t()}
  def check(text) when is_binary(text) do
    if byte_size(text) > @max_bytes do
      {:error, "a template is at most #{@max_bytes} bytes; this one is #{byte_size(text)}"}
    else
      with :ok <- placeholders_in_strings(text),
           {:ok, document} <- json(text),
           :ok <- object(document) do
        keys_plain(document)
      end
    end
  end

  def check(_other), do: {:error, "a template is a JSON document, as text"}

  defp placeholders_in_strings(text) do
    inside = string_bytes(text)

    Regex.scan(~r/\{\{(.*?)\}\}/s, text, return: :index)
    |> Enum.find_value(:ok, fn [{at, length}, {name_at, name_length}] ->
      placeholder = binary_part(text, at, length)
      name = binary_part(text, name_at, name_length)

      cond do
        not MapSet.member?(inside, at) ->
          {:error,
           "#{placeholder} on line #{line(text, at)} stands outside a JSON string; " <>
             "a placeholder stands only inside one, as in \"text\": \"#{placeholder}\""}

        name not in @placeholders ->
          {:error,
           "#{placeholder} on line #{line(text, at)} is not a placeholder; they are " <>
             Enum.map_join(@placeholders, " ", &"{{#{&1}}}")}

        true ->
          nil
      end
    end)
  end

  # The offsets of every byte inside a JSON string, its quotes left out, read as JSON reads
  # them: a backslash takes the byte after it with it.
  defp string_bytes(text), do: string_bytes(text, 0, false, MapSet.new())

  defp string_bytes(<<>>, _at, _inside, acc), do: acc

  defp string_bytes(<<"\\", _escaped, rest::binary>>, at, true, acc),
    do: string_bytes(rest, at + 2, true, acc |> MapSet.put(at) |> MapSet.put(at + 1))

  defp string_bytes(<<"\"", rest::binary>>, at, inside, acc),
    do: string_bytes(rest, at + 1, not inside, acc)

  defp string_bytes(<<_byte, rest::binary>>, at, true, acc),
    do: string_bytes(rest, at + 1, true, MapSet.put(acc, at))

  defp string_bytes(<<_byte, rest::binary>>, at, false, acc),
    do: string_bytes(rest, at + 1, false, acc)

  defp line(text, at), do: text |> binary_part(0, at) |> String.split("\n") |> length()

  defp json(text) do
    case Jason.decode(text) do
      {:ok, document} ->
        {:ok, document}

      {:error, %Jason.DecodeError{position: position}} ->
        {:error,
         "the template stops being JSON on line #{line(text, min(position, byte_size(text)))}"}
    end
  end

  defp object(%{}), do: :ok
  defp object(_other), do: {:error, "a template is a JSON object, { ... }, as a webhook takes"}

  defp keys_plain(document) do
    case Enum.find(keys(document), &String.contains?(&1, "{{")) do
      nil ->
        :ok

      key ->
        {:error, "the key #{inspect(key)} holds a placeholder; one stands in a value, not a key"}
    end
  end

  defp keys(%{} = map), do: Enum.flat_map(map, fn {key, value} -> [key | keys(value)] end)
  defp keys(list) when is_list(list), do: Enum.flat_map(list, &keys/1)
  defp keys(_value), do: []

  # -- filling one ------------------------------------------------------------------------

  @doc """
  The body a template makes of `values` (placeholder to text): every string filled, and the
  document written out as JSON. The template is one `check/1` passed.
  """
  @spec render(String.t(), %{String.t() => String.t() | nil}, String.t() | nil) ::
          {:ok, String.t()} | {:error, String.t()}
  def render(text, values, escape \\ nil) do
    with :ok <- check(text) do
      {:ok, text |> Jason.decode!() |> fill(values, escape) |> Jason.encode!()}
    end
  end

  defp fill(%{} = map, values, escape),
    do: Map.new(map, fn {key, value} -> {key, fill(value, values, escape)} end)

  defp fill(list, values, escape) when is_list(list),
    do: Enum.map(list, &fill(&1, values, escape))

  defp fill(string, values, escape) when is_binary(string) do
    Regex.replace(~r/\{\{([a-z_]+)\}\}/, string, fn _whole, name ->
      value = to_string(Map.get(values, name) || "")
      if name in @unescaped, do: value, else: escaped(value, escape)
    end)
  end

  defp fill(other, _values, _escape), do: other

  @doc "A value as a preset's escape writes it into a text."
  @spec escaped(String.t(), String.t() | nil) :: String.t()
  def escaped(value, "slack-mrkdwn") do
    value
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
  end

  def escaped(value, "rocketchat-markdown"),
    do: Regex.replace(~r/[\\*_~`\[\]>]/, value, "\\\\\\0")

  def escaped(value, _none), do: value

  @doc """
  The values one event fills a template with, for `person` (their display name) and their
  `handle` on the instance. `session_title` is the plane's title of the session, where it
  holds one.
  """
  @spec values(map(), String.t() | nil, String.t() | nil, String.t() | nil) :: %{
          String.t() => String.t()
        }
  def values(event, person, handle, session_title) do
    {title, summary} = words(event)

    %{
      "event" => event["event"],
      "title" => title,
      "summary" => summary,
      "link" => event["link"],
      "team" => event["team"],
      "session" => event["session_id"],
      "session_title" => session_title,
      "trigger" => event["trigger"],
      "state" => event["state"],
      "person" => person,
      "handle" => handle,
      "at" => event["at"]
    }
    |> Map.new(fn {key, value} -> {key, value || ""} end)
  end

  @doc """
  A made-up event for a preview and a test, of the team `team` where an instance has one:
  a session waiting for an answer, told to `person` with `handle`.
  """
  @spec sample(String.t() | nil, String.t() | nil, String.t() | nil) :: map()
  def sample(team, person, handle) do
    event = %{
      "event" => "waiting",
      "reason" => "question",
      "session_id" => "s-sample",
      "team" => team || "engineering",
      "trigger" => nil,
      "state" => "waiting",
      "link" => Events.link("s-sample"),
      "at" => DateTime.to_iso8601(DateTime.utc_now())
    }

    values(event, person || "Sam Sample", handle || "@sam", "A sample session")
  end

  @doc """
  The title and summary of an event: one line each, the plane's own words for the event
  and the reason it gave, never anything a session said.
  """
  @spec words(map()) :: {String.t(), String.t()}
  def words(%{"event" => "waiting", "reason" => "question"}),
    do: {"Waiting for you", "waiting for an answer"}

  def words(%{"event" => "waiting"}), do: {"Waiting for you", "waiting for an approval"}

  def words(%{"event" => "turn_ended", "reason" => "agent_failed"}),
    do: {"A turn failed", "the agent kept crashing and the session stopped"}

  def words(%{"event" => "turn_ended", "reason" => "tool_failures"}),
    do: {"A turn failed", "a tool kept failing"}

  def words(%{"event" => "turn_ended"}),
    do: {"A turn finished", "the session finished what was asked"}

  def words(%{"event" => "loop_stopped", "reason" => "goal_complete"}),
    do: {"A loop is done", "the goal is met"}

  def words(%{"event" => "loop_stopped"}),
    do: {"A loop stopped", "the loop stopped before its goal"}

  def words(%{"event" => "run_failed"}), do: {"A trigger's run failed", "the run failed"}
  def words(%{"event" => "run_ended"}), do: {"A trigger's run ended", "the run is done"}

  def words(%{"event" => "feedback", "state" => "raised"}),
    do: {"Your feedback was raised", "an administrator opened an issue for it"}

  def words(%{"event" => "feedback"}),
    do: {"Your feedback was closed", "an administrator closed it"}

  def words(_event), do: {"Troupe", "something happened in a session"}
end
