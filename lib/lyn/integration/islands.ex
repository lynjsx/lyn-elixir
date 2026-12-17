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
  """

  alias Lyn.Http.{App, Request, Response}

  def init(opts), do: opts

  def call(conn, opts) do
    app =
      case Keyword.get(opts, :app) do
        %App{} = a -> a
        lyn_json when is_binary(lyn_json) -> App.from_config(lyn_json)
        fun when is_function(fun, 0) -> fun.()
      end

    headers =
      Map.get(conn, :req_headers, [])
      |> Map.new(fn {k, v} -> {String.downcase(to_string(k)), to_string(v)} end)

    peer =
      case Map.get(conn, :remote_ip) do
        tuple when is_tuple(tuple) -> :inet.ntoa(tuple) |> to_string()
        _ -> "127.0.0.1"
      end

    qs = Map.get(conn, :query_string, "")
    path = Map.get(conn, :request_path, "/")
    uri = if qs != "", do: "#{path}?#{qs}", else: path
    body = Map.get(conn, :body_raw, "")

    req =
      Request.new(
        method: Map.get(conn, :method, "GET"),
        uri: uri,
        headers: headers,
        body: body,
        raw_peer: peer,
        https: Map.get(conn, :scheme) == :https
      )

    %Response{} = resp = App.handle(app, req)

    if Code.ensure_loaded?(Plug.Conn) do
      conn =
        Enum.reduce(resp.headers, conn, fn {k, v}, c ->
          apply(Plug.Conn, :put_resp_header, [c, String.downcase(k), v])
        end)

      conn =
        Enum.reduce(resp.cookies, conn, fn cookie_hdr, c ->
          apply(Plug.Conn, :put_resp_header, [c, "set-cookie", cookie_hdr])
        end)

      apply(Plug.Conn, :send_resp, [conn, resp.status, resp.body])
    else
      %{conn | status: resp.status, resp_headers: Map.to_list(resp.headers), resp_body: resp.body}
    end
  end
end
