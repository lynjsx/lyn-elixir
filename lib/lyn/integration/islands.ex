defmodule Lyn.Integration.Islands do
  @moduledoc """
  Embed interactive `.lynx` islands inside any Phoenix HEEx/EEx view or Plug application
  (Elixir equivalent of Laravel's `@lyn(...)` + `Islands`).
  """

  alias Lyn.Runtime.{BrowserRuntime, ComponentRegistry, Html}

  def render(component_name, props \\ %{}, children \\ nil) do
    ComponentRegistry.render(to_string(component_name), props, children) |> to_string()
  end

  def scripts(opts \\ []) do
    rpc_url = Keyword.get(opts, :rpc_url, "/_lyn/rpc")
    runtime_url = Keyword.get(opts, :runtime_url, "/_lyn/lyn.js")
    hmr_url = Keyword.get(opts, :hmr_url)

    comp_js = ComponentRegistry.collect_scripts(rpc_url: rpc_url, hmr_url: hmr_url)

    if comp_js == "" and is_nil(hmr_url) do
      ""
    else
      v = BrowserRuntime.version()
      rt = "<script data-lyn-runtime src=\"#{Html.escape(runtime_url)}?v=#{v}\"></script>"
      comp = if comp_js != "", do: "<script data-lyn-components>#{BrowserRuntime.escape_inline_script(comp_js)}</script>", else: ""
      rt <> "\n" <> comp
    end
  end
end

defmodule Lyn.Integration.Plug do
  @moduledoc """
  Drop-in Plug adapter (`plug Lyn.Integration.Plug, app: my_app`) for embedding
  a Lyn Elixir app inside Phoenix or any Plug router without requiring Plug as a compile dependency.

  It reads the body of the request itself, or takes what `Plug.Parsers` made of it, sends streams piece by piece, and
  halts the connection: plugs after it don't run.
  """

  alias Lyn.Http.{App, Request, Response, UploadedFile}
  alias Lyn.Routing.Endpoints

  def init(opts), do: opts

  def call(conn, opts) do
    app =
      case Keyword.get(opts, :app) do
        %App{} = a -> a
        lyn_json when is_binary(lyn_json) -> App.from_config(lyn_json)
        fun when is_function(fun, 0) -> fun.()
      end

    plug = Keyword.get(opts, :conn_module, Plug.Conn)
    headers = conn |> Map.get(:req_headers, []) |> Request.join_headers()

    {conn, resp} =
      case read_body(plug, conn, headers) do
        {:ok, conn, body} -> {conn, App.handle(app, request(plug, conn, headers, body))}
        {:too_large, conn} -> {conn, Response.json(%{"error" => "Payload Too Large"}, 413)}
      end

    if Code.ensure_loaded?(plug) do
      conn |> put_headers(plug, resp) |> send_answer(plug, resp) |> plug.halt()
    else
      %{conn | status: resp.status, resp_headers: Map.to_list(resp.headers), resp_body: resp.body}
    end
  end

  defp request(plug, conn, headers, body) do
    query = Map.get(conn, :query_string, "")
    path = Map.get(conn, :request_path, "/")
    remote = conn |> Map.get(:remote_ip) |> address()

    Request.new(
      [
        method: Map.get(conn, :method, "GET"),
        uri: if(query != "", do: "#{path}?#{query}", else: path),
        headers: headers,
        raw_peer: peer(plug, conn, remote),
        ip: Request.client_ip(remote, Map.get(headers, "x-forwarded-for")),
        https: Map.get(conn, :scheme) == :https
      ] ++ body
    )
  end

  # Who connected, as the web server knows it. conn.remote_ip may be what a plug in front (RemoteIp, Plug.RewriteOn) made
  # of a header, and a visitor can write any address in that
  defp peer(plug, conn, remote) do
    if Code.ensure_loaded?(plug) and function_exported?(plug, :get_peer_data, 1) do
      conn |> plug.get_peer_data() |> Map.get(:address) |> address()
    else
      remote
    end
  end

  # "" is nobody known, such as at the other end of a Unix socket
  defp address(ip) when is_tuple(ip) and tuple_size(ip) in [4, 8], do: ip |> :inet.ntoa() |> to_string()
  defp address(_), do: ""

  # What Request.new/1 should know about the body: its bytes, or what Plug.Parsers made of them when it came first
  defp read_body(plug, conn, headers) do
    type = Map.get(headers, "content-type", "")

    cond do
      is_binary(Map.get(conn, :body_raw)) -> {:ok, conn, [body: conn.body_raw]}
      is_map(Map.get(conn, :body_params)) and not is_struct(conn.body_params) -> {:ok, conn, parsed_body(conn.body_params, type)}
      Code.ensure_loaded?(plug) -> read_pieces(plug, conn, Endpoints.max_body_bytes(type), [])
      true -> {:ok, conn, []}
    end
  end

  defp read_pieces(plug, conn, left, acc) do
    case plug.read_body(conn, length: left, read_length: min(left, 1_000_000)) do
      {_, piece, conn} when byte_size(piece) > left -> {:too_large, conn}
      {:ok, piece, conn} -> {:ok, conn, [body: IO.iodata_to_binary(Enum.reverse([piece | acc]))]}
      {:more, piece, conn} when byte_size(piece) == left -> {:too_large, conn}
      {:more, piece, conn} -> read_pieces(plug, conn, left - byte_size(piece), [piece | acc])
      {:error, _} -> {:ok, conn, []}
    end
  end

  defp parsed_body(params, _type) when params == %{}, do: []

  defp parsed_body(params, type) do
    if String.contains?(type, "json") do
      # Plug.Parsers puts a body that isn't an object under "_json"
      [body: JSON.encode!(Map.get(params, "_json", params))]
    else
      {files, form} = Enum.split_with(params, fn {_, v} -> upload?(v) or (is_list(v) and v != [] and Enum.all?(v, &upload?/1)) end)
      [form: Map.new(form), files: Map.new(files, fn {k, v} -> {k, v |> List.wrap() |> Enum.map(&uploaded_file/1)} end)]
    end
  end

  defp upload?(value), do: match?(%{__struct__: Plug.Upload}, value)

  defp uploaded_file(upload) do
    UploadedFile.from_bytes(upload.filename || "upload.bin", File.read!(upload.path), upload.content_type || "application/octet-stream")
  end

  defp put_headers(conn, plug, resp) do
    {cookies, headers} = Enum.split_with(Response.wire_headers(resp), fn {k, _} -> String.downcase(k) == "set-cookie" end)
    conn = Enum.reduce(headers, conn, fn {k, v}, acc -> plug.put_resp_header(acc, String.downcase(k), v) end)

    case Enum.map(cookies, &elem(&1, 1)) ++ resp.cookies do
      [] -> conn
      # One header for each: put_resp_header would keep only the last
      all -> plug.prepend_resp_headers(conn, Enum.map(all, &{"set-cookie", &1}))
    end
  end

  defp send_answer(conn, plug, %Response{stream_fn: stream} = resp) when is_function(stream, 1) do
    conn = plug.send_chunked(conn, resp.status)
    ref = make_ref()
    Process.put(ref, conn)

    stream.(fn data ->
      case plug.chunk(Process.get(ref), data) do
        {:ok, conn} -> Process.put(ref, conn); :ok
        {:error, _} = error -> error
      end
    end)

    Process.delete(ref)
  end

  defp send_answer(conn, plug, resp), do: plug.send_resp(conn, resp.status, resp.body)
end
