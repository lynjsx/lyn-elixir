defmodule Lyn.Routing.Redirect do
  @moduledoc """
  Redirect control-flow exception raised by `Lyn.Page.redirect/3`.
  Enforces CR/LF/NUL rejection (H-08) and same-origin host checks (H-09) unless `external: true`.
  """

  defexception [:message, :url, :status, :external]

  @impl true
  def exception(opts) do
    url = Keyword.fetch!(opts, :url) |> to_string()
    status = Keyword.get(opts, :status, 302)
    external = !!Keyword.get(opts, :external, false)

    if Regex.match?(~r/[\x00-\x1F\x7F]/, url) do
      raise ArgumentError, "Redirect URL contains forbidden control characters"
    end

    %__MODULE__{message: "Redirect to #{url}", url: url, status: status, external: external}
  end

  @doc """
  Extracts the target host of a redirect URL for H-09 open-redirect validation.
  - Returns `nil` for safe relative URLs (`/login`, `?tab=1`, `about`).
  - Returns `""` for scheme-without-host URLs (`javascript:alert(1)`, `mailto:x`).
  - Returns lowercased host for `https://evil.test`, `//evil.test`, `/\\evil.test`, `\\\\evil.test`.
  """
  def target_host(url) when is_binary(url) do
    trimmed = String.trim_leading(url, " \t")
    normalized = String.replace(trimmed, "\\", "/")

    cond do
      String.starts_with?(normalized, "//") ->
        case URI.parse("http:" <> normalized) do
          %URI{host: h} when is_binary(h) and h != "" -> strip_brackets(String.downcase(h))
          _ -> ""
        end

      Regex.match?(~r/^[A-Za-z][A-Za-z0-9+.\-]*:/, normalized) ->
        case URI.parse(normalized) do
          %URI{host: h} when is_binary(h) and h != "" -> strip_brackets(String.downcase(h))
          _ -> ""
        end

      true ->
        nil
    end
  end

  def refuse_other_site!(%__MODULE__{external: true}), do: :ok

  def refuse_other_site!(%__MODULE__{url: url}, host_header \\ nil) do
    case target_host(url) do
      nil ->
        :ok

      "" ->
        raise ArgumentError, "Refused unsafe redirect URL: #{inspect(url)}"

      target ->
        current =
          case host_header do
            h when is_binary(h) and h != "" ->
              h |> String.split(":") |> hd() |> strip_brackets() |> String.downcase()

            _ ->
              nil
          end

        if current != nil and target == current do
          :ok
        else
          raise ArgumentError, "Refused cross-site redirect to #{inspect(url)} (pass external: true to allow)"
        end
    end
  end

  defp strip_brackets(h), do: h |> String.trim_leading("[") |> String.trim_trailing("]")
end

defmodule Lyn.Routing.NotFound do
  @moduledoc "404 control-flow exception raised by `Lyn.Page.not_found/0`."
  defexception message: "Not Found"
end

defmodule Lyn.Page do
  @moduledoc """
  Per-request page response controls: `title/1`, `meta/2`, `head/1`, `status/1`,
  `redirect/2`, `not_found/0`, `url/2`, `path/0` with layout layer precedence.
  """

  alias Lyn.Routing.{NotFound, Redirect}
  alias Lyn.Runtime.Html
  alias Lyn.State

  def begin(routes, path) do
    State.pput(:lyn_page, %{
      routes: routes,
      path: path,
      title: nil,
      title_layer: 1_000_000,
      layer: 0,
      status: 200,
      head: []
    })

    :ok
  end

  def layer(n) when is_integer(n) do
    st = page_state()
    State.pput(:lyn_page, %{st | layer: n})
    :ok
  end

  def title(t) when is_binary(t) do
    st = page_state()

    if st.layer <= st.title_layer do
      State.pput(:lyn_page, %{st | title: t, title_layer: st.layer})
    end

    :ok
  end

  def title(t), do: title(to_string(t))

  @doc "The title the page has so far."
  def current_title, do: page_state().title || "Lyn App"

  def status(code) when is_integer(code) and code >= 100 and code <= 599 do
    st = page_state()
    State.pput(:lyn_page, %{st | status: code})
    :ok
  end

  def status(code), do: raise(ArgumentError, "Invalid HTTP status #{inspect(code)}")

  def head(html) when is_binary(html) do
    st = page_state()
    new_head = if html in st.head, do: st.head, else: st.head ++ [html]
    State.pput(:lyn_page, %{st | head: new_head})
    :ok
  end

  def meta(name, content) do
    key = if Regex.match?(~r/^(?:og|article|book|profile|music|video|fb):/i, to_string(name)), do: "property", else: "name"
    tag = Html.element("meta", [{key, name}, {"content", content}]) |> to_string()
    head(tag)
  end

  def redirect(url, opts \\ []) do
    status = Keyword.get(opts, :status, 302)
    external = Keyword.get(opts, :external, false)
    raise Redirect, url: url, status: status, external: external
  end

  def not_found do
    raise NotFound
  end

  def path do
    page_state().path
  end

  def url(component, props \\ %{}) do
    st = page_state()

    if is_nil(st.routes) do
      raise RuntimeError, "Lyn.Page.url/2 works while a page renders"
    end

    Lyn.Routing.RouteTable.url_for(st.routes, to_string(component), props)
  end

  def finish do
    st = page_state()
    State.pdelete(:lyn_page)
    %{title: st.title, status: st.status, head: st.head}
  end

  defp page_state do
    State.pget(:lyn_page, %{
      routes: nil,
      path: "/",
      title: nil,
      title_layer: 1_000_000,
      layer: 0,
      status: 200,
      head: []
    })
  end
end
