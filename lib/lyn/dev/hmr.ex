defmodule Lyn.Dev.Hmr do
  @moduledoc """
  Instant Hot Module Reloading (`GET /_lyn/hmr`) with:
  - Native BEAM SSE push stream when `Accept: text/event-stream` (zero Go binary needed!).
  - Fast JSON `{code, css}` fingerprint polling fallback.
  - Guarded by `Studio.refuse_request/1` BEFORE global middleware/CORS (H-01).
  """

  alias Lyn.Http.{Request, Response}
  alias Lyn.Project

  @path "/_lyn/hmr"
  @max_files 5000

  @project_header "x-lyn-project"

  def path, do: @path

  defstruct [:project, :public_dir]

  def new(%Project{} = project, public_dir \\ nil) do
    %__MODULE__{project: project, public_dir: public_dir}
  end

  def fingerprint(%__MODULE__{project: proj, public_dir: pub_dir}) do
    code_files = Project.source_files(proj) |> Enum.take(@max_files)
    css_files = find_css_files(pub_dir || Path.join(proj.root, "public"))

    %{
      "code" => hash_file_list(code_files),
      "css" => hash_file_list(css_files)
    }
  end

  def response(%__MODULE__{} = hmr, %Request{} = req) do
    accept = String.downcase(Request.header(req, "accept", ""))
    project = %{"X-Lyn-Project" => project_id(hmr.project)}

    if String.contains?(accept, "text/event-stream") and Request.header(req, "x-lyn-poll") != "1" do
      # Native BEAM SSE push stream!
      Response.sse(fn emit ->
        initial = fingerprint(hmr)

        if emit.("retry: 1000\ndata: #{JSON.encode!(initial)}\n\n") == :ok do
          sse_watch_loop(hmr, emit, initial, 0)
        end
      end, project)
    else
      fp = fingerprint(hmr)

      Response.json(fp, 200, Map.merge(project, %{"Cache-Control" => "no-store", "X-Content-Type-Options" => "nosniff"}))
    end
  end

  @doc "What tells a project from others without showing its path: a hash of its folder, or of its file."
  def project_id(%Project{} = proj) do
    path = Path.expand(proj.single_file || proj.root)

    # (a folder has several paths where there are links)
    place =
      case File.stat(path) do
        {:ok, %{inode: inode, major_device: device}} when inode != 0 -> "#{device}:#{inode}"
        _ -> path
      end

    :crypto.hash(:sha256, place) |> binary_part(0, 8) |> Base.encode16(case: :lower)
  end

  @doc "Whether the development server of this project listens at host:port."
  def serves?(%Project{} = proj, host, port) do
    host = if host in ["0.0.0.0", "::"], do: "127.0.0.1", else: host
    url = String.to_charlist("http://#{if host =~ ":", do: "[#{host}]", else: host}:#{port}#{@path}")

    case :httpc.request(:get, {url, []}, [timeout: 3_000, autoredirect: false], []) do
      {:ok, {_, headers, _}} -> List.keyfind(headers, String.to_charlist(@project_header), 0) == {String.to_charlist(@project_header), String.to_charlist(project_id(proj))}
      _ -> false
    end
  end

  defp sse_watch_loop(hmr, emit, prev_fp, ticks) do
    Process.sleep(150)
    cur = fingerprint(hmr)

    res =
      cond do
        cur != prev_fp ->
          emit.("data: #{JSON.encode!(cur)}\n\n")

        rem(ticks, 100) == 99 ->
          # Keepalive comment every ~15s
          emit.(": ping\n\n")

        true ->
          :ok
      end

    if res == :ok do
      sse_watch_loop(hmr, emit, cur, ticks + 1)
    else
      :ok
    end
  end

  defp find_css_files(dir) do
    if is_binary(dir) and File.dir?(dir) do
      Path.wildcard(Path.join([dir, "**", "*.css"])) |> Enum.sort() |> Enum.take(@max_files)
    else
      []
    end
  end

  defp hash_file_list(files) do
    ctx =
      Enum.reduce(files, :crypto.hash_init(:sha256), fn f, acc ->
        case File.stat(f) do
          {:ok, %{mtime: mt, size: sz}} ->
            content_hash =
              case File.read(f) do
                {:ok, bin} -> :crypto.hash(:sha256, bin)
                _ -> <<>>
              end

            :crypto.hash_update(acc, "#{f}:#{inspect(mt)}:#{sz}:")
            |> :crypto.hash_update(content_hash)

          _ ->
            acc
        end
      end)

    ctx |> :crypto.hash_final() |> Base.encode16(case: :lower) |> binary_part(0, 16)
  end
end
