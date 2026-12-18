defmodule Llm.ProjectFiles do
  @moduledoc """
  Which files of a project are indexed: one policy shared by project memory
  and the persistent index.

  In a git checkout the candidates are the files git would track: tracked
  files plus untracked ones that no `.gitignore` excludes (`git ls-files
  --cached --others --exclude-standard`). That keeps out build output such
  as Rust's `target/`, generated files and anything the project already
  keeps out of version control, including private keys. Outside git, the
  directory is walked.

  The editor's own rules then apply (`Llm.Prompts.wanted_file?/1`: source
  and docs extensions; no `.git`, `_build`, `deps`, `node_modules`,
  `priv/static/assets` or dotfiles), and vendored and minified
  assets, lock files, files that look like secrets and files over a size
  limit. Skipped files are reported with a reason instead of disappearing.
  There is no limit on the number of files.
  """

  alias Llm.Prompts

  @default_max_file_bytes 512_000
  @vendored_segments [["assets", "vendor"], ["priv", "static"]]
  @lock_files ["package-lock.json", "npm-shrinkwrap.json"]

  @type entry :: %{
          path: String.t(),
          relative: String.t(),
          size: non_neg_integer(),
          mtime: integer()
        }

  @type skip_reason :: :too_large | :secret | :vendored | :minified | :lock_file | :unreadable

  @type listing :: %{files: [entry()], skipped: [%{relative: String.t(), reason: skip_reason()}]}

  @type opts :: [max_file_bytes: pos_integer(), max_files: pos_integer() | nil]

  @doc "Default per-file size limit in bytes."
  @spec default_max_file_bytes() :: pos_integer()
  def default_max_file_bytes, do: @default_max_file_bytes

  @doc """
  Lists the files to index under `root`, sorted by path, with size and
  mtime (POSIX seconds). `:max_files` caps the count only when given.
  """
  @spec list(String.t(), opts()) :: listing()
  def list(root, opts \\ []) when is_binary(root) and is_list(opts) do
    root = Path.expand(root)
    max_bytes = Keyword.get(opts, :max_file_bytes, @default_max_file_bytes)

    {files, skipped} =
      root
      |> candidates()
      |> Enum.filter(&Prompts.wanted_file?/1)
      |> Enum.reduce({[], []}, fn path, {files, skipped} ->
        relative = Path.relative_to(path, root)

        case classify(path, relative, max_bytes) do
          {:ok, entry} -> {[entry | files], skipped}
          {:skip, reason} -> {files, [%{relative: relative, reason: reason} | skipped]}
        end
      end)

    files = Enum.reverse(files)

    files =
      case Keyword.get(opts, :max_files) do
        limit when is_integer(limit) and limit > 0 -> Enum.take(files, limit)
        _no_limit -> files
      end

    %{files: files, skipped: Enum.reverse(skipped)}
  end

  @doc "Whether `root` is inside a git work tree (so `.gitignore` applies)."
  @spec git_work_tree?(String.t()) :: boolean()
  def git_work_tree?(root) do
    match?({:ok, _paths}, git_files(Path.expand(root)))
  end

  defp candidates(root) do
    case git_files(root) do
      {:ok, relative_paths} ->
        relative_paths
        |> Enum.map(&Path.join(root, &1))
        |> Enum.filter(&File.regular?/1)
        |> Enum.sort()

      :not_git ->
        Prompts.list_files_recursive(root)
    end
  end

  # Paths relative to `root`, NUL-separated so any file name is safe. A
  # root that an enclosing repository ignores (a scratch folder inside a
  # checkout) is walked instead, or nothing would be listed.
  defp git_files(root) do
    with {_inside, 0} <- git(root, ["rev-parse", "--is-inside-work-tree"]),
         {_ignored, 1} <- git(root, ["check-ignore", "-q", "."]),
         {output, 0} <-
           git(root, ["ls-files", "-z", "--cached", "--others", "--exclude-standard"]) do
      {:ok, output |> String.split(<<0>>, trim: true) |> Enum.uniq()}
    else
      _not_usable -> :not_git
    end
  rescue
    _no_git -> :not_git
  end

  defp git(root, args), do: System.cmd("git", ["-C", root | args], stderr_to_stdout: true)

  @doc "The reason a path (relative to its root) is skipped, or `nil`."
  @spec skip_reason(String.t()) :: skip_reason() | nil
  def skip_reason(relative) when is_binary(relative) do
    parts = Path.split(relative)
    basename = List.last(parts) || ""

    cond do
      secret?(parts, basename) -> :secret
      Enum.any?(@vendored_segments, &contains_segments?(parts, &1)) -> :vendored
      String.ends_with?(basename, ~w(.min.js .min.mjs .min.cjs .min.css)) -> :minified
      basename in @lock_files -> :lock_file
      true -> nil
    end
  end

  defp classify(path, relative, max_bytes) do
    case skip_reason(relative) do
      nil ->
        case File.stat(path, time: :posix) do
          {:ok, %{size: size}} when size > max_bytes ->
            {:skip, :too_large}

          {:ok, stat} ->
            {:ok, %{path: path, relative: relative, size: stat.size, mtime: stat.mtime}}

          {:error, _reason} ->
            {:skip, :unreadable}
        end

      reason ->
        {:skip, reason}
    end
  end

  # `.env*`, keys and certificates, and config files named for secrets
  # (`config/prod.secret.exs`).
  defp secret?(parts, basename) do
    String.starts_with?(basename, ".env") or
      Path.extname(basename) in [".pem", ".key"] or
      ("config" in parts and String.contains?(String.downcase(basename), "secret"))
  end

  defp contains_segments?(parts, segments) do
    parts
    |> Enum.chunk_every(length(segments), 1, :discard)
    |> Enum.any?(&(&1 == segments))
  end
end
