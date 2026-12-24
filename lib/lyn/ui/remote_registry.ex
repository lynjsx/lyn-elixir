defmodule Lyn.Ui.RemoteRegistry do
  @moduledoc """
  Components from a GitHub repository, for Studio's Online Explorer: listing them, reading their files, and installing one.

  Each has a folder of its own:

      components/<Name>/            (or components/<Category>/<Name>/)
        component/<Name>.lynx       the component to install (.lynx or .lex, like the demo)
        demo/Demo.lynx              how it is used
        docs/README.md, faq/FAQ.md, preview/preview.svg

  A `registry.json` at the root of the repository says more about them; without one, the folders are the list.

  A branch moves, so what was listed may not be what is installed later. Every call first asks which commit a branch
  points to and reads the files of that commit, and an install records it in `lyn-ui.lock.json`, with the hash of what was
  downloaded and of the installed file. The same file of the same commit must have the same hash the next time.
  """

  alias Lyn.Compiler.SourceFile
  alias Lyn.Dev.PortInfo
  alias Lyn.Http.{Outbound, SafeJson}
  alias Lyn.Project
  alias Lyn.State
  alias Lyn.Ui.UiKit

  @ns :remote_registry
  @default_branch "main"
  @lock_file "lyn-ui.lock.json"

  # The most bytes read of one file or listing: a component is a few KB
  @max_bytes 5_242_880
  # Seconds that a listing is kept, and that a branch is taken to point to the same commit: a demo reads two files of one
  @listing_ttl 300
  @commit_ttl 60
  # GitHub answers within a second, or it isn't reachable: Studio says so rather than waiting
  @timeout 8.0

  def default_repo, do: PortInfo.components_repo()
  def default_branch, do: @default_branch
  def lock_file, do: @lock_file

  @doc "For tests: `fun` gets a URL and gives `{:ok, body}`, `{:error, {:http, status}}` or `{:error, reason}`."
  def set_fetcher(fun), do: State.put_global(@ns, :fetcher, fun)
  def reset, do: State.clear_global(@ns)

  # --- Listing ----------------------------------------------------------------------------------------------------------

  @doc """
  The components of a repository, as Studio's page takes them (`ui/remote`), without `installed`. `commit` is the one the
  branch pointed to: giving it as `branch` to `preview/2` or `install_pinned/3` reads those very files. A listing is kept
  for five minutes in `cache_dir:`, unless `refresh: true`.
  """
  def list(opts \\ []) do
    repo = repo!(opts)
    branch = branch!(opts)
    cache = with dir when is_binary(dir) <- Keyword.get(opts, :cache_dir), do: Path.join(dir, "remote-ui-#{sha256("#{repo}@#{branch}")}.json")

    case if(cache && not Keyword.get(opts, :refresh, false), do: kept(cache)) do
      %{} = listing ->
        %{listing | "cached" => true}

      nil ->
        listing = look(repo, branch)
        if cache, do: keep(cache, listing)
        listing
    end
  end

  defp look(repo, branch) do
    case resolve_commit(repo, branch) do
      # No such branch, or a repository without commits
      nil -> listing(repo, branch, "github", [], nil)
      commit -> from_registry(repo, branch, commit) || from_folders(repo, branch, commit)
    end
  end

  defp from_registry(repo, branch, commit) do
    with {:ok, body} <- fetch(raw_url(repo, commit, "registry.json")),
         {:ok, json} <- JSON.decode(body),
         entries when is_list(entries) <- if(is_map(json), do: json["components"] || [], else: json) do
      listing(repo, branch, "registry.json", Enum.flat_map(entries, &registered(&1, repo, commit)), commit)
    else
      _ -> nil
    end
  end

  defp registered(%{"file" => file} = entry, repo, commit) when is_binary(file) do
    file = String.trim_leading(file, "/")

    if component_file?(file) do
      from = if is_map(entry["contributor"]), do: entry["contributor"], else: %{}
      asset = fn key, allowed? -> with path when is_binary(path) <- entry[key], path = String.trim_leading(path, "/"), true <- allowed?.(path), do: path, else: (_ -> nil) end
      image = asset.("image", &image_file?/1)

      [
        %{
          "name" => text(entry["name"], component_name(file)),
          "version" => text(entry["version"], "1.0.0"),
          "description" => text(entry["description"]),
          "category" => text(entry["category"], "General"),
          "author" => text(from["name"] || entry["author"], owner(repo)),
          "website" => website(from["website"] || entry["website"]),
          "contributedAt" => text(from["date"] || entry["contributedAt"] || entry["date"]),
          "tags" => entry["tags"] |> List.wrap() |> Enum.map(&text/1) |> Enum.reject(&(&1 == "")),
          "file" => file,
          "demo" => asset.("demo", &asset_file?/1),
          "docs" => asset.("docs", &asset_file?/1),
          "faq" => asset.("faq", &asset_file?/1),
          "image" => image,
          "imageUrl" => image && raw_url(repo, commit, image),
          "kind" => kind(file)
        }
      ]
    else
      []
    end
  end

  defp registered(_, _, _), do: []

  # Without a registry.json: the files of the repository, by the folders they are in
  defp from_folders(repo, branch, commit) do
    paths =
      case fetch("https://api.github.com/repos/#{repo}/git/trees/#{commit}?recursive=1") do
        {:ok, body} ->
          case JSON.decode(body) do
            {:ok, %{"tree" => nodes}} when is_list(nodes) -> for %{"type" => "blob", "path" => path} when is_binary(path) <- nodes, do: path
            _ -> []
          end

        {:error, {:http, status}} when status in [404, 409] ->
          []

        {:error, why} ->
          raise "Could not query the GitHub repository #{repo} (#{reason(why)})"
      end

    {packages, singles} =
      Enum.reduce(paths, {[], []}, fn path, {packages, singles} ->
        case package(path) do
          {key, section} -> {add_file(packages, key, section, path), singles}
          nil -> {packages, if(component_file?(path), do: singles ++ [path], else: singles)}
        end
      end)

    items =
      for {{category, name}, %{component: file} = files} <- packages do
        tags = [String.downcase(category), kind(file)] ++ for section <- [:demo, :docs, :faq], files[section], do: to_string(section)
        found(repo, commit, name, category, "Component package from #{repo}", file, files, tags)
      end ++
        for file <- singles do
          folder = Path.dirname(file)
          category = if folder == ".", do: "General", else: folder |> Path.basename() |> upcase_first()
          found(repo, commit, component_name(file), category, "Component from #{repo} (#{file})", file, %{}, [String.downcase(category), kind(file)])
        end

    listing(repo, branch, "github-tree", items, commit)
  end

  defp found(repo, commit, name, category, description, file, files, tags) do
    %{
      "name" => name,
      "version" => "1.0.0",
      "description" => description,
      "category" => category,
      "author" => owner(repo),
      "website" => "https://github.com/#{owner(repo)}",
      "contributedAt" => "",
      "tags" => Enum.uniq(tags),
      "file" => file,
      "demo" => files[:demo],
      "docs" => files[:docs],
      "faq" => files[:faq],
      "image" => files[:preview],
      "imageUrl" => files[:preview] && raw_url(repo, commit, files[:preview]),
      "kind" => kind(file)
    }
  end

  defp package(path) do
    section = "(component|demo|docs|faq|preview)/.+\\z"

    case Regex.run(~r/\Acomponents\/([A-Za-z0-9_-]+)\/([A-Za-z0-9_-]+)\/#{section}/, path) do
      [_, category, name, section] ->
        {{category |> String.split(["-", "_"]) |> Enum.map_join(" ", &upcase_first/1), name}, String.to_existing_atom(section)}

      nil ->
        case Regex.run(~r/\A(?:components\/)?([A-Za-z0-9_-]+)\/#{section}/, path) do
          [_, name, section] -> {{"Components", name}, String.to_existing_atom(section)}
          nil -> nil
        end
    end
  end

  # The first file of each kind counts
  defp add_file(packages, key, section, path) do
    allowed? =
      case section do
        :component -> component_file?(path)
        :preview -> image_file?(path)
        _ -> asset_file?(path)
      end

    if allowed? do
      case List.keyfind(packages, key, 0) do
        {_, files} -> List.keyreplace(packages, key, 0, {key, Map.put_new(files, section, path)})
        nil -> packages ++ [{key, %{section => path}}]
      end
    else
      packages
    end
  end

  defp listing(repo, branch, source, items, commit) do
    %{
      "repo" => repo,
      "branch" => branch,
      "commit" => commit,
      "source" => source,
      "empty" => items == [],
      "cached" => false,
      "categories" => items |> Enum.map(& &1["category"]) |> Enum.reject(&(&1 == "")) |> Enum.uniq() |> Enum.sort(),
      "tags" => items |> Enum.flat_map(& &1["tags"]) |> Enum.map(&(&1 |> String.trim() |> String.downcase())) |> Enum.reject(&(&1 == "")) |> Enum.uniq() |> Enum.sort(),
      "items" => items
    }
  end

  defp kept(file) do
    with {:ok, %{mtime: at}} <- File.stat(file, time: :posix),
         true <- (System.system_time(:second) - at) in 0..(@listing_ttl - 1),
         {:ok, body} <- File.read(file),
         {:ok, %{"items" => items, "cached" => _} = listing} when is_list(items) <- JSON.decode(body) do
      listing
    else
      _ -> nil
    end
  end

  # Without a word when it can't be written: the next one asks GitHub again
  defp keep(file, listing) do
    tmp = "#{file}.#{random()}.tmp"
    with :ok <- File.mkdir_p(Path.dirname(file)), :ok <- File.write(tmp, SafeJson.encode(listing), [:exclusive]), do: File.rename(tmp, file)
  end

  # --- Reading and installing -------------------------------------------------------------------------------------------

  @doc "A file of the repository: a component, a demo, docs or a FAQ. `branch:` may be a commit."
  def preview(file, opts \\ []) when is_binary(file) do
    repo = repo!(opts)
    branch = branch!(opts)
    file = String.trim_leading(file, "/")
    if not asset_file?(file), do: raise(ArgumentError, "Invalid remote component file path: #{inspect(file)}")
    commit = resolve_commit(repo, branch) || raise(ArgumentError, "#{repo} has no branch or commit #{inspect(branch)}")
    url = raw_url(repo, commit, file)

    body =
      case fetch_again(url, repo, commit, file) do
        {:ok, body} -> body
        {:error, why} -> raise "Could not fetch #{file} from #{repo} (#{reason(why)})"
      end

    bundle = with true <- kind(file) == "bundle", {:ok, %{} = bundle} <- JSON.decode(body), do: bundle, else: (_ -> nil)

    %{
      "file" => file,
      "kind" => if(String.ends_with?(file, ".md"), do: "markdown", else: kind(file)),
      "source" => if(bundle && is_binary(bundle["source"]), do: bundle["source"], else: String.replace_invalid(body)),
      "bundle" => bundle,
      "repo" => repo,
      "branch" => branch,
      "commit" => commit,
      "url" => url,
      "sha256" => sha256(body)
    }
  end

  # The files' own server sometimes fails for a moment; GitHub's API has them too
  defp fetch_again(url, repo, commit, file) do
    with {:error, {:http, status}} = failed when status >= 500 <- fetch(url) do
      with {:ok, body} <- fetch("https://api.github.com/repos/#{repo}/contents/#{file |> String.split("/") |> Enum.map_join("/", &URI.encode_www_form/1)}?ref=#{commit}"),
           {:ok, %{"content" => content}} when is_binary(content) <- JSON.decode(body),
           {:ok, file} <- Base.decode64(content, ignore: :whitespace) do
        {:ok, file}
      else
        _ -> failed
      end
    end
  end

  @doc """
  Installs a component into `dest_dir` and records it in the lock file of the project (`project_root:`). `commit:` installs
  that commit, the one a listing was read at, and not what the branch points to by now. Gives `%{"path", "commit",
  "sha256", ...}`, where `sha256` is of the installed file.
  """
  def install_pinned(file, dest_dir, opts \\ []) when is_binary(file) do
    file = String.trim_leading(file, "/")
    if not component_file?(file), do: raise(ArgumentError, "Only .lynx, .lex or .lyn-ui.json component files can be installed: #{inspect(file)}")
    commit = Keyword.get(opts, :commit)
    if commit != nil and not commit?(commit), do: raise(ArgumentError, "Not a full commit id: #{inspect(commit)}")

    branch = branch!(opts)
    read = file |> preview(if commit, do: Keyword.put(opts, :branch, commit), else: opts) |> Map.put("branch", branch)
    project = Keyword.get(opts, :project)
    root = Keyword.get(opts, :project_root) || (project && project.root) || File.cwd!()
    lock_path = Path.join(root, @lock_file)
    refuse_changed!(read_lock!(lock_path), read, lock_path)
    force = Keyword.get(opts, :force, false)

    path =
      if read["kind"] == "bundle" do
        UiKit.install(read["bundle"] || read["source"], dest_dir, overwrite: force, project: project)
      else
        name = file |> SourceFile.name() |> Macro.camelize() |> UiKit.component_name!()
        dest = UiKit.file(name, dest_dir, project)
        UiKit.check!(read["source"], name, dest, project)
        UiKit.write_new(dest, read["source"], force)
        dest
      end

    entry =
      read
      |> Map.take(["repo", "branch", "commit", "file", "url"])
      |> Map.merge(%{
        "sourceSha256" => read["sha256"],
        "sha256" => path |> File.read!() |> sha256(),
        "installedAt" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
      })

    record!(lock_path, Path.relative_to(path, root), entry, path)
    Map.merge(entry, %{"path" => path, "lockFile" => lock_path})
  end

  # A commit's content never changes
  defp refuse_changed!(lock, read, lock_path) do
    for {_, entry} <- lock,
        entry["repo"] == read["repo"] and entry["file"] == read["file"] and entry["commit"] == read["commit"] and entry["sourceSha256"] != read["sha256"] do
      raise "#{read["file"]} from #{read["repo"]}@#{read["commit"]} doesn't match the sha256 in #{lock_path}:" <>
              " the download was changed on the way, nothing was installed"
    end
  end

  # Added to the file as it is by now: another install may have written its own since
  defp record!(lock_path, key, entry, installed) do
    :global.trans({{__MODULE__, lock_path}, self()}, fn ->
      # (files of earlier versions have the installed path inside the entry)
      others = for {name, old} <- read_lock!(lock_path), name != key and old["installedPath"] != key, do: {name, old}
      lock = %{"lockfileVersion" => 1, "components" => {:object, Enum.sort([{key, entry} | others])}}
      tmp = "#{lock_path}.#{random()}.tmp"

      with :ok <- File.write(tmp, SafeJson.encode(lock) <> "\n", [:exclusive]), :ok <- File.rename(tmp, lock_path) do
        :ok
      else
        {:error, why} -> raise "Installed #{installed}, but could not write #{lock_path}: #{:file.format_error(why)}"
      end
    end, [node()])
  end

  @doc "The installed files that aren't as they were installed: `[%{\"key\", \"status\"}]`, `missing` or `modified`."
  def verify_lock(lock_path) when is_binary(lock_path) do
    for {key, entry} <- lock_path |> read_lock!() |> Enum.sort(),
        path = Path.expand(entry["installedPath"] || key, Path.dirname(lock_path)),
        status = lock_status(path, entry["sha256"]),
        do: %{"key" => key, "status" => status}
  end

  defp lock_status(path, expected) do
    case File.read(path) do
      {:ok, content} -> if sha256(content) != expected, do: "modified"
      _ -> "missing"
    end
  end

  # Never taken for empty when it can't be read: it is the record of what was installed
  defp read_lock!(path) do
    case File.read(path) do
      {:error, :enoent} ->
        %{}

      {:ok, text} ->
        case if(String.trim(text) == "", do: {:ok, %{"components" => %{}}}, else: JSON.decode(text)) do
          {:ok, %{"components" => %{} = entries}} -> Map.filter(entries, fn {_, entry} -> is_map(entry) end)
          _ -> raise "#{path} is not a Lyn UI lock file"
        end

      {:error, why} ->
        raise "Cannot read #{path}: #{:file.format_error(why)}"
    end
  end

  # --- GitHub -----------------------------------------------------------------------------------------------------------

  @doc "The commit a branch points to (a commit is given back as it is), or nil when there is no such branch, or no commit yet."
  def resolve_commit(repo, branch) do
    repo = repo!(repo: repo)
    branch = branch!(branch: branch)
    now = System.monotonic_time(:second)

    cond do
      commit?(branch) ->
        String.downcase(branch)

      match?({_, at} when now - at < @commit_ttl, State.get_global(@ns, {:commit, repo, branch})) ->
        elem(State.get_global(@ns, {:commit, repo, branch}), 0)

      true ->
        case fetch("https://api.github.com/repos/#{repo}/commits/#{URI.encode(branch, &(URI.char_unreserved?(&1) or &1 == ?/))}") do
          {:ok, body} ->
            with {:ok, %{"sha" => sha}} when is_binary(sha) <- JSON.decode(body), true <- commit?(sha) do
              State.put_global(@ns, {:commit, repo, branch}, {String.downcase(sha), now})
              String.downcase(sha)
            else
              # Not falling back to the branch's name: then nothing would say which code was installed
              _ -> raise "Could not resolve #{repo}@#{branch} to a commit: GitHub's answer has none"
            end

          # 404: no such repository or branch; 409: an empty repository; 422: no commit of that name
          {:error, {:http, status}} when status in [404, 409, 422] ->
            nil

          {:error, {:http, status}} when status in [301, 302, 307, 308] ->
            raise "#{repo} has moved on GitHub: use its current owner/name"

          {:error, why} ->
            raise "Could not resolve #{repo}@#{branch} to a commit (#{reason(why)})"
        end
    end
  end

  defp reason({:http, status}) when status in [403, 429], do: "HTTP #{status}: GitHub answers only so many requests an hour, try again later"
  defp reason({:http, status}), do: "HTTP #{status}"
  defp reason(:too_large), do: "it is larger than #{@max_bytes} bytes"
  defp reason(:timeout), do: "no answer within #{trunc(@timeout)} seconds"
  defp reason({:failed_connect, _}), do: "GitHub can't be reached"
  defp reason(_), do: "the connection failed"

  defp fetch(url) do
    case State.get_global(@ns, :fetcher) do
      fun when is_function(fun, 1) ->
        fun.(url)

      _ ->
        case Outbound.request(:get, url, headers: [{"User-Agent", "lyn-elixir"}], timeout: @timeout, max_bytes: @max_bytes) do
          {:ok, %{status: 200, body: body}} -> {:ok, body}
          {:ok, %{status: status}} -> {:error, {:http, status}}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp raw_url(repo, commit, file) do
    "https://raw.githubusercontent.com/#{repo}/#{commit}/" <> (file |> String.split("/") |> Enum.map_join("/", &URI.encode(&1, fn c -> URI.char_unreserved?(c) end)))
  end

  # --- What is allowed --------------------------------------------------------------------------------------------------

  defp repo!(opts) do
    repo = Keyword.get(opts, :repo) || default_repo()

    if is_binary(repo) and Regex.match?(~r/\A[A-Za-z0-9_-][A-Za-z0-9_.-]*\/[A-Za-z0-9_-][A-Za-z0-9_.-]*\z/, repo) do
      repo
    else
      raise ArgumentError, "Invalid GitHub repository: use owner/name"
    end
  end

  defp branch!(opts) do
    branch = Keyword.get(opts, :branch) || @default_branch

    if is_binary(branch) and Regex.match?(~r/\A[A-Za-z0-9_][A-Za-z0-9_.\/-]*\z/, branch) and not String.contains?(branch, "..") do
      branch
    else
      raise ArgumentError, "Invalid branch name"
    end
  end

  defp commit?(text), do: Regex.match?(~r/\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/i, text)

  defp component_file?(file), do: safe_path?(file) and (SourceFile.source?(file) or String.ends_with?(file, ".lyn-ui.json"))
  defp asset_file?(file), do: component_file?(file) or (safe_path?(file) and String.ends_with?(file, ".md"))
  defp image_file?(file), do: safe_path?(file) and String.ends_with?(String.downcase(file), [".svg", ".png", ".jpg", ".jpeg", ".webp"])

  defp safe_path?(file), do: String.valid?(file) and not String.starts_with?(file, "/") and not String.contains?(file, ["..", "\\"]) and not Regex.match?(~r/[\x00-\x1f\x7f]/, file)

  # Anyone may add to a repository: a `javascript:` address isn't a website
  defp website(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host}} when is_binary(host) and host != "" and is_binary(scheme) -> if String.downcase(scheme) in ["http", "https"], do: url
      _ -> nil
    end
  end

  defp website(_), do: nil

  # What a registry says as text; anything else is as if it weren't there
  defp text(value, default \\ "")
  defp text(value, _) when is_binary(value), do: String.replace_invalid(value)
  defp text(value, _) when is_number(value), do: to_string(value)
  defp text(_, default), do: default

  defp component_name(file), do: file |> Path.basename() |> String.replace_suffix(".lyn-ui.json", "") |> SourceFile.without_extension() |> Macro.camelize()
  defp kind(file), do: if(String.ends_with?(file, ".lyn-ui.json"), do: "bundle", else: "lyn")
  defp owner(repo), do: repo |> String.split("/") |> hd()
  defp upcase_first(text), do: String.upcase(String.slice(text, 0, 1)) <> String.slice(text, 1..-1//1)
  defp random, do: Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
  defp sha256(text), do: Base.encode16(:crypto.hash(:sha256, text), case: :lower)

  @doc "Where a project keeps the record of what was installed."
  def lock_path(%Project{root: root}), do: Path.join(root, @lock_file)
end
