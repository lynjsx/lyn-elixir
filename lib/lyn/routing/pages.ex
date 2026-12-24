defmodule Lyn.Routing.Pages do
  @moduledoc """
  File-based & `@route` page renderer with H-09 anti-open-redirect canonicalization,
  hierarchical `<lyn-slot>` layouts, `Page` metadata, `<meta name="lyn-*">`, and zero-JS static pages.
  """

  alias Lyn.Auth
  alias Lyn.Dev.Profiler
  alias Lyn.Http.{Attributes, Request, Response}
  alias Lyn.Page
  alias Lyn.Permissions
  alias Lyn.Project
  alias Lyn.Routing.{NotFound, Redirect, RouteTable}
  alias Lyn.Runtime.{BrowserRuntime, ComponentRegistry, Html, RpcError}
  alias Lyn.Validation.ValidationError

  defstruct project: nil,
            rpc_path: "/_lyn/rpc",
            runtime_path: "/_lyn/lyn.js",
            hmr_url: nil,
            lang: "en",
            head_fn: nil

  def new(project, opts \\ []) do
    %__MODULE__{
      project: project,
      rpc_path: Keyword.get(opts, :rpc_path, "/_lyn/rpc"),
      runtime_path: Keyword.get(opts, :runtime_path, "/_lyn/lyn.js"),
      hmr_url: Keyword.get(opts, :hmr_url),
      lang: Keyword.get(opts, :lang, "en"),
      head_fn: Keyword.get(opts, :head_fn)
    }
  end

  def handle(%__MODULE__{} = pages, %Request{} = req) do
    if req.method not in ["GET", "HEAD"] do
      Response.text("Method Not Allowed", 405, %{"Allow" => "GET, HEAD"})
    else
      # H-09: Canonicalize path safely (collapse // and encode \ so //evil.com never redirects off-site!)
      canon = canonical_path(req.path)

      if canon != req.path do
        qs =
          case String.split(req.uri, "?", parts: 2) do
            [_, q] when q != "" -> "?" <> q
            _ -> ""
          end

        Response.redirect(canon <> qs, 308)
      else
        routes = Project.route_table(pages.project)
        dispatch_page(pages, routes, req)
      end
    end
  end

  @doc """
  H-09: Collapses repeated slashes, trims trailing slash, and encodes backslashes, spaces and control characters: a browser
  leaves tabs and line ends out of an address, so `/<tab>/evil.test` in a redirect would be `//evil.test` to it.
  """
  def canonical_path(path) when is_binary(path) do
    escaped = Regex.replace(~r/[\x00-\x20\x7f\\]/, path, fn <<byte>> -> "%" <> Base.encode16(<<byte>>) end)
    collapsed = Regex.replace(~r/\/{2,}/, escaped, "/")
    trimmed = String.trim_trailing(collapsed, "/")
    if trimmed == "", do: "/", else: trimmed
  end

  defp dispatch_page(pages, routes, req) do
    # In development a file with a mistake in it shows, also when pages could go on with its last version
    if pages.hmr_url != nil do
      with [error | _] <- Project.broken_files(pages.project), do: raise(error)
    end

    case RouteTable.match_page(routes, req.path) do
      {route, path_params} ->
        Profiler.note_route("page", route.path, route.component.fqn, path_params)
        query_props = bind_query_props(route.component.params, path_params, req.query)
        props = Map.merge(query_props, path_params)
        render_with_layouts(pages, routes, route.component, route.layouts, props, req, 200, false)

      nil ->
        render_not_found(pages, routes, req)
    end
  end

  defp render_not_found(pages, routes, req) do
    case routes.not_found do
      nil ->
        resp = Response.html("<!doctype html><html><head><meta charset=\"utf-8\"><title>404 Not Found</title></head><body><h1>404 Not Found</h1></body></html>", 404)
        strip_head_body(resp, req)

      %{component: nf_comp, layouts: layouts} ->
        render_with_layouts(pages, routes, nf_comp, layouts, %{}, req, 404, true)
    end
  end

  defp render_with_layouts(pages, routes, comp, layouts, props, req, default_status, is_404?) do
    # Wrap outermost layout inward -> page component with Attributes.wrap_http (H-13)
    chain = layouts ++ [comp]

    run_wrapped(chain, req, props, fn ->
      Page.begin(routes, req.path, Project.title(pages.project))
      ComponentRegistry.reset_used()
      rand_prefix = "pe-" <> (:crypto.strong_rand_bytes(3) |> Base.encode16(case: :lower)) <> "-"
      ComponentRegistry.set_id_prefix(rand_prefix)

      try do
        Page.layer(0)
        page_html = ComponentRegistry.render(comp.fqn, props) |> to_string()

        wrapped_body =
          layouts
          |> Enum.reverse()
          |> Enum.with_index(1)
          |> Enum.reduce(page_html, fn {lay, layer_idx}, inner_html ->
            Page.layer(layer_idx)
            slot_html = Lyn.Runtime.RawHtml.new("<lyn-slot data-pe-slot=\"#{Html.escape(lay.fqn)}\">#{inner_html}</lyn-slot>")
            ComponentRegistry.render(lay.fqn, %{"children" => slot_html}, slot_html) |> to_string()
          end)

        final_body = "<lyn-slot data-pe-slot=\"\">#{wrapped_body}</lyn-slot>"
        meta = Page.finish()
        status = if default_status == 404, do: 404, else: meta.status

        html_doc = build_document(pages, final_body, meta, layouts)
        resp = Response.html(html_doc, status, %{"Vary" => "X-Lyn-Navigate"})
        strip_head_body(resp, req)
      rescue
        r in Redirect ->
          _ = Page.finish()
          Redirect.refuse_other_site!(r, Request.header(req, "host"))
          Response.redirect(r.url, r.status, %{}, external: true)

        _ in NotFound ->
          _ = Page.finish()
          not_found(pages, routes, req, is_404?)

        # An error meant for the visitor, as find_or_fail!, authorize! and validate! raise it
        e in [RpcError, ValidationError] ->
          _ = Page.finish()
          visitor_error(e, pages, routes, req, is_404?)
      end
    end)
  end

  defp not_found(_pages, _routes, _req, true), do: Response.text("404 Not Found", 404)
  defp not_found(pages, routes, req, false), do: render_not_found(pages, routes, req)

  defp visitor_error(e, pages, routes, req, is_404?) do
    cond do
      Request.expects_json?(req) -> Response.json(%{"error" => e.message}, e.status)
      e.status == 404 -> not_found(pages, routes, req, is_404?)
      e.status == 401 and canonical_path(Request.path_of(Auth.login_redirect())) != req.path -> Response.redirect(Auth.login_redirect(), external: true)
      true -> Response.text(e.message, e.status)
    end
  end

  defp run_wrapped([], _req, _props, leaf), do: leaf.()

  defp run_wrapped([meta | rest], req, props, leaf) do
    Attributes.wrap_http(
      meta,
      req,
      fn -> run_wrapped(rest, req, props, leaf) end,
      is_page: true,
      args: props
    )
  end

  defp build_document(pages, body_html, meta, layouts) do
    title = meta.title || Project.title(pages.project)
    nav_mode = if pages.project.navigation == "spa", do: "spa", else: "mpa"
    layouts_csv = Enum.map_join(layouts, ",", & &1.fqn)
    rt_ver = BrowserRuntime.version()

    comp_js = ComponentRegistry.collect_scripts(rpc_url: pages.rpc_path, hmr_url: pages.hmr_url)
    needs_spa? = nav_mode == "spa"
    needs_hmr? = pages.hmr_url != nil
    needs_runtime? = comp_js != "" or needs_spa? or needs_hmr?

    perm_meta =
      if ComponentRegistry.asks_for_permissions?() do
        "<meta name=\"lyn-permissions\" content=\"#{Html.escape(JSON.encode!(Permissions.effective_permissions()))}\">"
      else
        ""
      end

    hmr_meta =
      if needs_hmr?, do: "<meta name=\"lyn-hmr\" content=\"#{Html.escape(pages.hmr_url)}\">", else: ""

    extra_head =
      [
        if(is_function(pages.head_fn, 0), do: pages.head_fn.(), else: ""),
        Enum.join(meta.head, "\n")
      ]
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("\n")

    scripts =
      if needs_runtime? do
        parts = [
          "<script data-lyn-runtime src=\"#{Html.escape(pages.runtime_path)}?v=#{rt_ver}\"></script>",
          if(needs_spa? or needs_hmr?,
            do: "<script data-lyn-runtime src=\"#{Html.escape(pages.runtime_path)}?part=nav&amp;v=#{rt_ver}\"></script>",
            else: ""
          ),
          if(needs_hmr?,
            do: "<script data-lyn-runtime src=\"#{Html.escape(pages.runtime_path)}?part=hmr&amp;v=#{rt_ver}\"></script>",
            else: ""
          ),
          if(comp_js != "",
            do: "<script data-lyn-components>#{BrowserRuntime.escape_inline_script(comp_js)}</script>",
            else: ""
          )
        ]

        Enum.reject(parts, &(&1 == "")) |> Enum.join("\n")
      else
        ""
      end

    """
    <!doctype html>
    <html lang="#{Html.escape(pages.lang)}">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <meta name="lyn-navigation" content="#{nav_mode}">
    <meta name="lyn-layouts" content="#{Html.escape(layouts_csv)}">
    <meta name="lyn-version" content="#{rt_ver}">
    <meta name="lyn-rpc" content="#{Html.escape(pages.rpc_path)}">
    #{perm_meta}#{hmr_meta}
    <title>#{Html.escape(title)}</title>
    <style>lyn-slot{display:contents}</style>
    #{extra_head}
    </head>
    <body>
    #{body_html}
    #{scripts}
    </body>
    </html>
    """
  end

  defp bind_query_props(params, path_params, query) do
    Enum.reduce(params, %{}, fn p, acc ->
      if Map.has_key?(path_params, p.name) or p.name == "children" do
        acc
      else
        case Map.fetch(query, p.name) do
          {:ok, raw} ->
            case RouteTable.cast(raw, p.type) do
              {:ok, v} -> Map.put(acc, p.name, v)
              :error -> Map.put(acc, p.name, p.default)
            end

          :error ->
            acc
        end
      end
    end)
  end

  defp strip_head_body(resp, %Request{method: "HEAD"}), do: %{resp | body: ""}
  defp strip_head_body(resp, _req), do: resp
end
