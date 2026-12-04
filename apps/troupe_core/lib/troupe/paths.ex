defmodule Troupe.Paths do
  @moduledoc """
  Platform locations for configuration and state.

  Config lives in `$XDG_CONFIG_HOME/troupe` (Linux, macOS) or `%APPDATA%\\troupe`
  (Windows), all of a person's own files in that one directory (`config_dir/0`); state —
  session logs — in `$XDG_STATE_HOME/troupe` or `%LOCALAPPDATA%\\troupe`. Nothing Troupe
  writes ever lands in the user's repository, which is why every caller goes through here
  instead of joining paths itself. `docs/user/configuration/files.md` is the page that
  says where each file is. Every state file Troupe keeps is written through
  `write_atomic/3`.
  """

  alias Troupe.Protocol.Digest

  @app "troupe"

  @doc """
  The one directory that holds a person's own files: `config.yaml`, `mcp.json`,
  `credentials.json`, and `agents/`, `skills/` and `commands/`.
  """
  @spec config_dir() :: Path.t()
  def config_dir, do: config_dir(:os.type())

  defp config_dir(os_type) do
    case override("TROUPE_CONFIG_HOME") do
      nil -> Path.join(default_config_home(os_type), @app)
      dir -> dir
    end
  end

  @doc """
  A file of the config directory, by name, for the files an older build kept elsewhere:
  `credentials.json` and `mcp.json`.

  On Windows those two were under `~\\.config\\troupe` (or `%XDG_CONFIG_HOME%\\troupe`)
  while `config.yaml` was under `%APPDATA%\\troupe`. One found there, and not here, is
  moved here the first time it is asked for, and made readable by its owner alone, so a
  person's sign-in and servers keep working and every later read and write is of the one
  copy. Nothing is moved when `TROUPE_CONFIG_HOME` names the directory, which the older
  build honoured too, nor when both places hold one: this one is read, and the other is
  left as it is. Elsewhere the two places were always the same.

  Options: `:os` stands in for this machine's `:os.type()`, and `:run` for the program
  that restricts a file on Windows (`Troupe.OwnerOnly.restrict/2`).
  """
  @spec config_file(String.t(), keyword()) :: Path.t()
  def config_file(name, opts \\ []) do
    os_type = Keyword.get(opts, :os, :os.type())
    path = Path.join(config_dir(os_type), name)
    _ = adopt(path, name, os_type, opts)
    path
  end

  defp adopt(path, name, {:win32, _} = os_type, opts) do
    with nil <- override("TROUPE_CONFIG_HOME"),
         false <- File.exists?(path),
         home when is_binary(home) <- older_config_home(),
         from = Path.join([home, @app, name]),
         true <- File.regular?(from) and Path.expand(from) != Path.expand(path),
         :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- move(from, path) do
      Troupe.OwnerOnly.restrict(path, Keyword.put(opts, :os, os_type))
    else
      _not_moved -> :ok
    end
  end

  defp adopt(_path, _name, _os_type, _opts), do: :ok

  # Where the older build looked: `XDG_CONFIG_HOME`, else `.config` in the home directory.
  defp older_config_home do
    case {override("XDG_CONFIG_HOME"), System.user_home()} do
      {nil, nil} -> nil
      {nil, home} -> Path.join(home, ".config")
      {dir, _home} -> dir
    end
  end

  @doc """
  Write `content` to `path` whole or not at all, the directory made first: into a file
  beside it with a name of its own, then renamed over it. A reader, or a crash, sees the
  old file or the new one and never half of one; the temporary file is in the same
  directory because a rename is only atomic within one filesystem, and it is removed
  whenever the write does not complete. `:ok`, or the `File` error that stopped it.

  `owner_only: true` makes the file readable by its owner alone (`Troupe.OwnerOnly`)
  before anything is in it, so a secret is at no moment in a file another account could
  read, and the rename keeps that access. `:rename` stands in for `File.rename/2`.
  """
  @spec write_atomic(Path.t(), iodata(), keyword()) :: :ok | {:error, File.posix()}
  def write_atomic(path, content, opts \\ []) do
    temporary = "#{path}.#{Base.url_encode64(:crypto.strong_rand_bytes(6))}.tmp"
    rename = Keyword.get(opts, :rename, &File.rename/2)

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(temporary, "", [:exclusive]),
         :ok <- if(opts[:owner_only], do: Troupe.OwnerOnly.restrict(temporary), else: :ok),
         :ok <- File.write(temporary, content),
         :ok <- rename.(temporary, path) do
      :ok
    else
      {:error, _reason} = error ->
        _ = File.rm(temporary)
        error
    end
  end

  @doc """
  Write `content` to `path` only if the file still holds what its writer last read:
  `expected` is the `"sha256:<hex>"` of those bytes, as `Troupe.Protocol.Digest.tagged/1`
  writes it, or `nil` to write whatever the file holds. Answers `{:ok, previous}`, the
  bytes the file held before (`nil` where there were none), or `{:error, {:changed,
  current}}` with what it holds now (`nil` where it is gone) and nothing written, or the
  `File` error that stopped the write.

  The compare and the write are one step: every writer that comes through here holds the
  path's lock from its read to its write, so no other write through here lands between
  them, the ones that compare nothing included. `:write` puts the bytes on disk,
  `write_atomic/2` unless given; `:before` runs once the check has passed, just before the
  write.
  """
  @spec write_if(Path.t(), iodata(), String.t() | nil, keyword()) ::
          {:ok, binary() | nil} | {:error, {:changed, binary() | nil}} | {:error, File.posix()}
  def write_if(path, content, expected, opts \\ []) do
    write = Keyword.get(opts, :write, &write_atomic/2)
    before = Keyword.get(opts, :before, fn -> :ok end)

    :global.trans({{__MODULE__, Path.expand(path)}, self()}, fn ->
      current =
        case File.read(path) do
          {:ok, bytes} -> bytes
          {:error, _reason} -> nil
        end

      if stale?(current, expected) do
        {:error, {:changed, current}}
      else
        _ = before.()
        put(write, path, content, current)
      end
    end)
  end

  defp put(write, path, content, current) do
    case write.(path, content) do
      :ok -> {:ok, current}
      {:error, _reason} = error -> error
    end
  end

  defp stale?(_current, nil), do: false
  defp stale?(nil, _expected), do: true
  defp stale?(current, expected), do: Digest.tagged(current) != expected

  # A rename, or across volumes a copy and then the original removed.
  defp move(from, to) do
    case File.rename(from, to) do
      :ok ->
        :ok

      {:error, :exdev} ->
        with :ok <- File.cp(from, to), do: File.rm(from)

      error ->
        error
    end
  end

  @doc """
  Directory holding `sessions/`.

  An explicit override wins over the environment, which wins over the platform
  default. The explicit form exists so an embedding caller — or a test — can isolate
  its state without setting a process-global environment variable.
  """
  @spec state_dir(Path.t() | nil) :: Path.t()
  def state_dir(explicit \\ nil)
  def state_dir(explicit) when is_binary(explicit) and explicit != "", do: explicit

  def state_dir(_) do
    case override("TROUPE_STATE_HOME") do
      nil -> Path.join(default_state_home(), @app)
      dir -> dir
    end
  end

  @doc """
  Where one session's event log lives:
  `<state>/sessions/<workspace-hash>/<session-id>/`.
  """
  @spec session_dir(Path.t(), String.t(), Path.t() | nil) :: Path.t()
  def session_dir(workspace_root, session_id, state_dir \\ nil) do
    Path.join([state_dir(state_dir), "sessions", workspace_hash(workspace_root), session_id])
  end

  @doc "Directory holding every session recorded for one workspace."
  @spec workspace_sessions_dir(Path.t(), Path.t() | nil) :: Path.t()
  def workspace_sessions_dir(workspace_root, state_dir \\ nil) do
    Path.join([state_dir(state_dir), "sessions", workspace_hash(workspace_root)])
  end

  @doc """
  A short, stable, filesystem-safe digest of a workspace path.

  16 characters of url-safe base64 over a SHA-256: readable in a path listing, and
  wide enough that a collision is not a practical concern.
  """
  @spec workspace_hash(Path.t()) :: String.t()
  def workspace_hash(workspace_root) do
    :sha256
    |> :crypto.hash(normalize_for_hash(workspace_root))
    |> Base.url_encode64(padding: false)
    |> binary_part(0, 16)
  end

  @doc """
  A path as a person on this platform writes it: with backslashes on Windows, where one
  joined onto `%APPDATA%` otherwise prints as `C:\\Users\\me\\AppData\\Roaming/troupe`,
  and with the drive letter Windows itself shows, where `File.cwd!/0` says
  `c:/Users/me`. For showing only; every path Troupe opens works either way, and nothing
  stored is ever written through here.
  """
  @spec display(Path.t(), {atom(), atom()}) :: String.t()
  def display(path, os_type \\ :os.type())
  # A plane's address, which names where a cached organisation document came from
  # (Decision 869), is a URL wherever it is shown.
  def display("http://" <> _ = url, _os_type), do: url
  def display("https://" <> _ = url, _os_type), do: url
  def display(path, {:win32, _}), do: path |> to_string() |> String.replace("/", "\\") |> drive()
  def display(path, _os_type), do: to_string(path)

  defp drive(<<letter, ?:, rest::binary>>) when letter in ?a..?z, do: <<letter - 32, ?:, rest::binary>>
  defp drive(path), do: path

  @doc "Per-project overrides: `<workspace>/.troupe/`."
  @spec project_dir(Path.t()) :: Path.t()
  def project_dir(workspace_root), do: Path.join(workspace_root, ".troupe")

  @doc """
  A directory written so that a glob built on it matches that directory and no other.

  This is `Troupe.Protocol.Glob.escape/1`, which says why. It lives in the protocol so
  that a bundle's skills and the TUI's `@file` completion escape exactly as the core does.
  """
  @spec glob_escape(Path.t()) :: String.t()
  defdelegate glob_escape(path), to: Troupe.Protocol.Glob, as: :escape

  @doc """
  `Path.wildcard/1`, listing and reading the directories from the calling process (#589).

  Every file operation in the VM that takes a name, `File.stat/1`, `File.ls/1` and
  `Path.wildcard/1` among them, is a call to one process, the file server, which answers
  them one at a time. A glob over a state directory is one call for every directory it goes
  through, thousands with a few thousand sessions, and each waits behind every other
  process's file operations: under load a listing took longer than its callers' fifteen
  seconds. Here the directories are listed and the names stat'ed in the caller, so a glob
  costs its own system calls and waits on nobody's. It matches what `Path.wildcard/1`
  matches, hidden files left out.
  """
  @spec wildcard(Path.t()) :: [Path.t()]
  def wildcard(glob) do
    glob
    |> String.to_charlist()
    |> :filelib.wildcard(Troupe.Paths.Local)
    |> Enum.map(&IO.chardata_to_string/1)
  end

  defmodule Local do
    @moduledoc false
    # What `:filelib.wildcard/2` asks of a file module, answered without the file server:
    # `:raw` where `:file` takes it, and `:prim_file` for a directory's names, which is what
    # the file server itself calls. Hidden names are dropped, as `Path.wildcard/1` drops them.

    def read_file_info(file), do: :file.read_file_info(file, [:raw])

    def read_link_info(file), do: :file.read_link_info(file, [:raw])

    def list_dir(dir) do
      case :prim_file.list_dir(dir) do
        {:ok, files} -> {:ok, for(file <- files, hd(file) != ?., do: file)}
        other -> other
      end
    end
  end

  defp override(var) do
    case System.get_env(var) do
      nil -> nil
      "" -> nil
      dir -> dir
    end
  end

  defp default_config_home(os_type) do
    case os_type do
      {:win32, _} -> System.get_env("APPDATA") || fallback_home(".config")
      _ -> System.get_env("XDG_CONFIG_HOME") || fallback_home(".config")
    end
  end

  defp default_state_home do
    case :os.type() do
      {:win32, _} -> System.get_env("LOCALAPPDATA") || fallback_home(".local/state")
      _ -> System.get_env("XDG_STATE_HOME") || fallback_home(".local/state")
    end
  end

  defp fallback_home(suffix) do
    Path.join(System.user_home!(), suffix)
  end

  # Windows paths are compared case-insensitively, so hash them that way too:
  # otherwise `C:\Repo` and `c:\repo` would get separate session histories.
  defp normalize_for_hash(path) do
    normalized = String.replace(path, "\\", "/")

    case :os.type() do
      {:win32, _} -> String.downcase(normalized)
      _ -> normalized
    end
  end
end
