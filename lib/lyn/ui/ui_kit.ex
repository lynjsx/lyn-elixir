defmodule Lyn.Ui.UiKit do
  @moduledoc """
  Built-in shareable UI components (`DataTable`, `Pagination`, `VirtualList`, `CrudPanel`)
  and `.lyn-ui.json` (`lyn-ui/v1`) export/install tooling.
  """

  alias Lyn.Compiler.FileCompiler
  alias Lyn.Dev.Studio

  @schema "lyn-ui/v1"

  def schema, do: @schema

  def catalog do
    [
      %{
        "name" => "DataTable",
        "version" => "1.0.0",
        "category" => "Data",
        "description" => "Interactive searchable, sortable, selectable, paginated data table component."
      },
      %{
        "name" => "Pagination",
        "version" => "1.0.0",
        "category" => "Navigation",
        "description" => "Zero-JS static SSR/SPA pagination bar with page window and ellipses."
      },
      %{
        "name" => "VirtualList",
        "version" => "1.0.0",
        "category" => "Data",
        "description" => "Viewport-windowed virtual scrolling list for large datasets."
      },
      %{
        "name" => "CrudPanel",
        "version" => "1.0.0",
        "category" => "Forms",
        "description" => "Client-side searchable Create/Read/Update/Delete table and inline form panel."
      }
    ]
  end

  def add(component_name, dest_dir, opts \\ []) when is_binary(component_name) do
    overwrite = Keyword.get(opts, :overwrite, false)
    clean = component_name |> String.trim() |> String.replace(~r/[^A-Za-z0-9_]/, "")
    src_path = Studio.find_priv_file!("ui_components/#{clean}.lynx")
    File.mkdir_p!(dest_dir)
    dest = Path.join(dest_dir, "#{Macro.underscore(clean)}.lynx")

    if File.exists?(dest) and not overwrite do
      raise RuntimeError, "Component file already exists: #{dest} (pass force: true to overwrite)"
    end

    File.write!(dest, File.read!(src_path))
    dest
  end

  def export(lynx_file, out_file \\ nil, meta \\ %{}) when is_binary(lynx_file) do
    source = File.read!(lynx_file)
    compiled = FileCompiler.compile_source(source, file: lynx_file)

    if compiled.components == [] do
      raise RuntimeError, "Cannot export #{lynx_file}: file declares no components"
    end

    default_name = hd(compiled.components).name

    bundle = %{
      "schema" => @schema,
      "name" => Map.get(meta, "name") || Map.get(meta, :name) || default_name,
      "version" => Map.get(meta, "version") || Map.get(meta, :version) || "1.0.0",
      "description" => Map.get(meta, "description") || Map.get(meta, :description) || "",
      "author" => Map.get(meta, "author") || Map.get(meta, :author) || "",
      "license" => "MIT",
      "tags" => List.wrap(Map.get(meta, "tags") || Map.get(meta, :tags) || []),
      "components" => Enum.map(compiled.components, & &1.name),
      "source" => source
    }

    if is_binary(out_file) and out_file != "" do
      File.mkdir_p!(Path.dirname(out_file))
      File.write!(out_file, JSON.encode!(bundle))
    end

    bundle
  end

  def install(path_or_json, dest_dir, opts \\ []) do
    overwrite = Keyword.get(opts, :overwrite, false)

    bundle =
      cond do
        is_map(path_or_json) -> path_or_json
        is_binary(path_or_json) and File.regular?(path_or_json) -> path_or_json |> File.read!() |> JSON.decode!()
        is_binary(path_or_json) -> JSON.decode!(path_or_json)
      end

    if bundle["schema"] != @schema do
      raise ArgumentError, "Unsupported UI bundle schema: #{inspect(bundle["schema"])}"
    end

    name = to_string(bundle["name"] || "")

    if not Regex.match?(~r/^[A-Za-z][A-Za-z0-9_]*\z/, name) do
      raise ArgumentError, "Unsafe UI bundle component name: #{inspect(name)}"
    end

    source = bundle["source"] || raise(ArgumentError, "UI bundle missing 'source'")
    _ = FileCompiler.compile_source(source, file: "#{name}.lynx")

    File.mkdir_p!(dest_dir)
    dest = Path.join(dest_dir, "#{Macro.underscore(name)}.lynx")

    if File.exists?(dest) and not overwrite do
      raise RuntimeError, "Destination file already exists: #{dest}"
    end

    File.write!(dest, source)
    dest
  end
end

defmodule Lyn.Ui.RemoteRegistry do
  @moduledoc """
  Supply-chain-hardened remote component registry with commit-SHA pinning,
  `lyn-ui.lock.json` integrity verification, and tamper detection.
  """

  alias Lyn.Http.Outbound
  alias Lyn.State
  alias Lyn.Ui.UiKit

  @ns :remote_registry
  @default_repo "lyn-framework/components"
  @default_branch "main"
  @lock_file "lyn-ui.lock.json"

  def default_repo, do: @default_repo
  def default_branch, do: @default_branch
  def lock_file, do: @lock_file

  def set_fetcher(fun), do: State.put_global(@ns, :fetcher, fun)
  def reset, do: State.clear_global(@ns)

  def list(opts \\ []) do
    repo = validate_repo!(Keyword.get(opts, :repo, @default_repo))
    branch = validate_branch!(Keyword.get(opts, :branch, @default_branch))
    commit = resolve_commit(repo, branch)
    url = "https://raw.githubusercontent.com/#{repo}/#{commit}/registry.json"

    case fetch_url(url) do
      {:ok, raw} ->
        case JSON.decode(raw) do
          {:ok, %{"components" => list}} when is_list(list) ->
            Enum.map(list, &Map.put(&1, "commit", commit))

          _ ->
            []
        end

      _ ->
        []
    end
  end

  def preview(file, opts \\ []) do
    repo = validate_repo!(Keyword.get(opts, :repo, @default_repo))
    branch = validate_branch!(Keyword.get(opts, :branch, @default_branch))
    clean = validate_rel_path!(file)
    commit = resolve_commit(repo, branch)
    url = "https://raw.githubusercontent.com/#{repo}/#{commit}/#{clean}"

    case fetch_url(url) do
      {:ok, source} -> %{"file" => clean, "repo" => repo, "branch" => branch, "commit" => commit, "source" => source}
      {:error, r} -> %{"error" => "Failed to fetch #{clean}: #{inspect(r)}"}
    end
  end

  def install_pinned(file, dest_dir, opts \\ []) do
    repo = validate_repo!(Keyword.get(opts, :repo, @default_repo))
    branch = validate_branch!(Keyword.get(opts, :branch, @default_branch))
    clean = validate_rel_path!(file)
    commit = Keyword.get(opts, :commit) || resolve_commit(repo, branch)
    project_root = Keyword.get(opts, :project_root, File.cwd!())
    force = Keyword.get(opts, :force, false)

    url = "https://raw.githubusercontent.com/#{repo}/#{commit}/#{clean}"

    source =
      case fetch_url(url) do
        {:ok, s} -> s
        {:error, r} -> raise RuntimeError, "Failed to download #{url}: #{inspect(r)}"
      end

    source_sha = sha256_hex(source)
    lock_path = Path.join(project_root, @lock_file)
    lock_data = read_lock(lock_path)
    lock_key = "#{repo}:#{clean}"

    # Tamper detection: refuse if same repo+file+commit has different sourceSha256
    case get_in(lock_data, ["components", lock_key]) do
      %{"commit" => ^commit, "sourceSha256" => prev_sha} when prev_sha != source_sha ->
        raise RuntimeError, "Tamper detected for #{lock_key} at #{commit}: SHA-256 mismatch!"

      _ ->
        :ok
    end

    dest =
      if String.ends_with?(clean, ".lyn-ui.json") do
        UiKit.install(source, dest_dir, overwrite: force)
      else
        File.mkdir_p!(dest_dir)
        out = Path.join(dest_dir, Path.basename(clean))
        if File.exists?(out) and not force, do: raise(RuntimeError, "File already exists: #{out}")
        File.write!(out, source)
        out
      end

    installed_sha = sha256_hex(File.read!(dest))

    entry = %{
      "repo" => repo,
      "branch" => branch,
      "commit" => commit,
      "file" => clean,
      "url" => url,
      "installedPath" => Path.relative_to(dest, project_root),
      "sourceSha256" => source_sha,
      "sha256" => installed_sha,
      "installedAt" => DateTime.utc_now() |> DateTime.to_iso8601()
    }

    new_lock = %{
      "lockfileVersion" => 1,
      "components" => Map.put(lock_data["components"] || %{}, lock_key, entry)
    }

    File.write!(lock_path, JSON.encode!(new_lock))
    %{"path" => dest, "commit" => commit, "sha256" => installed_sha}
  end

  def verify_lock(lock_path) when is_binary(lock_path) do
    root = Path.dirname(lock_path)
    lock_data = read_lock(lock_path)

    (lock_data["components"] || %{})
    |> Enum.flat_map(fn {key, entry} ->
      full = Path.expand(entry["installedPath"] || "", root)

      cond do
        not File.regular?(full) -> [%{"key" => key, "status" => "missing"}]
        sha256_hex(File.read!(full)) != entry["sha256"] -> [%{"key" => key, "status" => "modified"}]
        true -> []
      end
    end)
  end

  defp resolve_commit(repo, branch) do
    if Regex.match?(~r/^[0-9a-f]{40,64}\z/i, branch) do
      branch
    else
      url = "https://api.github.com/repos/#{repo}/commits/#{URI.encode_www_form(branch)}"

      case fetch_url(url) do
        {:ok, raw} ->
          case JSON.decode(raw) do
            {:ok, %{"sha" => sha}} when is_binary(sha) -> sha
            _ -> branch
          end

        _ ->
          branch
      end
    end
  end

  defp fetch_url(url) do
    case State.get_global(@ns, :fetcher) do
      fun when is_function(fun, 1) ->
        fun.(url)

      _ ->
        case Outbound.request(:get, url, headers: [{"User-Agent", "Lyn-Elixir/0.8"}], timeout: 10.0) do
          {:ok, %{status: s, body: b}} when s in 200..299 -> {:ok, b}
          {:ok, %{status: s}} -> {:error, {:http, s}}
          {:error, r} -> {:error, r}
        end
    end
  end

  defp read_lock(path) do
    case File.read(path) do
      {:ok, raw} -> case JSON.decode(raw) do {:ok, m} when is_map(m) -> m; _ -> %{} end
      _ -> %{}
    end
  end

  defp validate_repo!(repo) do
    if Regex.match?(~r/^[A-Za-z0-9_.\-]+\/[A-Za-z0-9_.\-]+\z/, to_string(repo)), do: to_string(repo), else: raise(ArgumentError, "Invalid repo")
  end

  defp validate_branch!(b) do
    s = to_string(b)
    if s == "" or String.contains?(s, ["..", "\\", <<0>>]), do: raise(ArgumentError, "Invalid branch"), else: s
  end

  defp validate_rel_path!(p) do
    s = to_string(p)
    if s == "" or String.contains?(s, ["..", "\\", <<0>>]) or String.starts_with?(s, "/"), do: raise(ArgumentError, "Invalid path"), else: s
  end

  defp sha256_hex(bin), do: :crypto.hash(:sha256, bin) |> Base.encode16(case: :lower)
end
