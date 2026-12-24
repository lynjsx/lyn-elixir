defmodule Lyn.Runtime.PageRenderer do
  @moduledoc "Standalone HTML5 document builder for single-component or static builds."

  alias Lyn.Permissions
  alias Lyn.Runtime.{BrowserRuntime, ComponentRegistry, Html}

  def render_document(component_name, props \\ %{}, opts \\ []) do
    title = Keyword.get(opts, :title, "Lyn App")
    lang = Keyword.get(opts, :lang, "en")
    rpc_url = Keyword.get(opts, :rpc_url, "/_lyn/rpc")
    runtime_url = Keyword.get(opts, :runtime_url, "/_lyn/lyn.js")
    inline_runtime = Keyword.get(opts, :inline_runtime, false)
    head_extra = Keyword.get(opts, :head, "")
    hmr_url = Keyword.get(opts, :hmr_url)

    ComponentRegistry.reset_used()
    body = ComponentRegistry.render(component_name, props) |> to_string()
    comp_js = ComponentRegistry.collect_scripts(rpc_url: rpc_url, hmr_url: hmr_url)
    has_js? = comp_js != "" or hmr_url != nil

    perm_meta =
      if ComponentRegistry.asks_for_permissions?() do
        perms_json = JSON.encode!(Permissions.effective_permissions())
        "<meta name=\"lyn-permissions\" content=\"#{Html.escape(perms_json)}\">"
      else
        ""
      end

    hmr_meta =
      if hmr_url, do: "<meta name=\"lyn-hmr\" content=\"#{Html.escape(hmr_url)}\">", else: ""

    scripts =
      if has_js? do
        v = BrowserRuntime.version()

        rt_tag =
          if inline_runtime or is_nil(runtime_url) do
            "<script data-lyn-runtime>#{BrowserRuntime.escape_inline_script(BrowserRuntime.script("lyn"))}</script>"
          else
            "<script data-lyn-runtime src=\"#{Html.escape(runtime_url)}?v=#{v}\"></script>"
          end

        hmr_tag =
          if hmr_url do
            if inline_runtime or is_nil(runtime_url) do
              "<script data-lyn-runtime>#{BrowserRuntime.escape_inline_script(BrowserRuntime.script("nav"))}\n#{BrowserRuntime.escape_inline_script(BrowserRuntime.script("hmr"))}</script>"
            else
              "<script data-lyn-runtime src=\"#{Html.escape(runtime_url)}?part=nav&amp;v=#{v}\"></script><script data-lyn-runtime src=\"#{Html.escape(runtime_url)}?part=hmr&amp;v=#{v}\"></script>"
            end
          else
            ""
          end

        comp_tag =
          if comp_js != "" do
            "<script data-lyn-components>#{BrowserRuntime.escape_inline_script(comp_js)}</script>"
          else
            ""
          end

        rt_tag <> hmr_tag <> comp_tag
      else
        ""
      end

    """
    <!doctype html>
    <html lang="#{Html.escape(lang)}">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <meta name="lyn-rpc" content="#{Html.escape(rpc_url)}">
    #{perm_meta}#{hmr_meta}
    <title>#{Html.escape(title)}</title>
    #{head_extra}
    </head>
    <body>
    #{body}
    #{scripts}
    </body>
    </html>
    """
  end
end

defmodule Lyn.Runtime.Helpers do
  @moduledoc """
  Ergonomic helper functions imported into every compiled `.lynx` module for SSR + server function parity.
  """

  alias Lyn.Config.{Config, Env}
  alias Lyn.Db
  alias Lyn.Permissions
  alias Lyn.Queue
  alias Lyn.Runtime.{Html, RawHtml}
  alias Lyn.Ui.ZIndex
  alias Lyn.Validation.Validator

  @doc false
  # Code with the line it has in its .lynx file (see Lyn.Compiler.FileCompiler)
  defmacro lyn_at_line(line, code), do: at_line(code, line)

  defp at_line({:lyn_at_line, meta, args}, line), do: {:lyn_at_line, Keyword.put(meta, :line, line), args}
  defp at_line({f, meta, args}, line), do: {at_line(f, line), meta |> Keyword.delete(:column) |> Keyword.put(:line, line), at_line(args, line)}
  defp at_line({a, b}, line), do: {at_line(a, line), at_line(b, line)}
  defp at_line(list, line) when is_list(list), do: Enum.map(list, &at_line(&1, line))
  defp at_line(other, _line), do: other

  def env(key, default \\ nil), do: Env.get(to_string(key), default)
  def config(key, default \\ nil), do: Config.get(to_string(key), default)
  def db(table_name, connection \\ "default"), do: Db.table(to_string(table_name), connection)
  def validate!(data, rules, messages \\ %{}), do: Validator.validate!(data, rules, messages)
  def validate(data, rules, messages \\ %{}), do: Validator.validate!(data, rules, messages)

  def dispatch(job, payload \\ %{}, opts \\ []), do: Queue.dispatch(job, payload, opts)
  def job_progress(job_id, connection \\ nil), do: Queue.progress(job_id, connection)

  def is_allowed(permission, user \\ :__current__), do: Permissions.allowed?(permission, user)
  def isAllowed(permission, user \\ :__current__), do: Permissions.allowed?(permission, user)

  def z_index(layer \\ "base", offset \\ 0), do: ZIndex.layer(layer, offset)
  def z_index_next(layer \\ "modal"), do: ZIndex.next(layer)
  def z_index_current(layer \\ "modal"), do: ZIndex.current(layer)
  def z_index_release(layer, value), do: ZIndex.release(layer, value)

  def raw_html(html), do: RawHtml.new(html)
  def escape_html(s), do: Html.escape(s)
  def json_encode(v), do: JSON.encode!(v)

  def json_decode(s) when is_binary(s) do
    case JSON.decode(s) do
      {:ok, v} -> v
      _ -> nil
    end
  end

  def slugify(s) do
    s
    |> to_string()
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
    |> case do
      "" -> "general"
      slug -> slug
    end
  end

  def humanize(s) do
    s
    |> to_string()
    |> String.replace(~r/([a-z])([A-Z])/, "\\1 \\2")
    |> String.replace(~r/[_.\-]+/, " ")
    |> String.trim()
    |> String.split()
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  def number_format(num, decimals \\ 0, dec_point \\ ".", thousands_sep \\ ",") do
    d = max(0, trunc(decimals))
    n = to_float_num(num)
    neg = if n < 0, do: "-", else: ""
    fixed = :erlang.float_to_binary(abs(n) * 1.0, decimals: d)

    case String.split(fixed, ".") do
      [int_part, frac_part] ->
        neg <> group_thousands(int_part, thousands_sep) <> dec_point <> frac_part

      [int_part] ->
        neg <> group_thousands(int_part, thousands_sep)
    end
  end

  defp group_thousands(digits, sep) do
    digits
    |> String.reverse()
    |> String.graphemes()
    |> Enum.chunk_every(3)
    |> Enum.map_join(sep, &Enum.join/1)
    |> String.reverse()
  end

  defp to_float_num(n) when is_float(n), do: n
  defp to_float_num(n) when is_integer(n), do: n * 1.0
  defp to_float_num(s) when is_binary(s) do
    case Float.parse(String.trim(s)) do
      {f, _} -> f
      :error -> 0.0
    end
  end
  defp to_float_num(_), do: 0.0

  def sprintf(fmt, args) when is_binary(fmt) and is_list(args) do
    {out, _} =
      Regex.split(~r/%[+\-0 #]*\d*(?:\.\d+)?[dfsxXo%]/, fmt, include_captures: true)
      |> Enum.reduce({[], args}, fn token, {acc, rem_args} ->
        cond do
          token == "%%" ->
            {[ "%" | acc], rem_args}

          String.starts_with?(token, "%") ->
            [v | tail] = if rem_args == [], do: [nil], else: rem_args
            {[format_spec(token, v) | acc], tail}

          true ->
            {[token | acc], rem_args}
        end
      end)

    out |> Enum.reverse() |> Enum.join()
  end

  defp format_spec(spec, val) do
    case Regex.run(~r/^%([+\-0 #]*)(\d+)?(?:\.(\d+))?([dfsxXo])\z/, spec) do
      [_, flags, width_s, prec_s, conv] ->
        raw =
          case conv do
            "d" -> Integer.to_string(trunc(to_float_num(val)))
            "f" ->
              p = if prec_s != "", do: String.to_integer(prec_s), else: 6
              :erlang.float_to_binary(to_float_num(val) * 1.0, decimals: p)
            "x" -> Integer.to_string(trunc(to_float_num(val)), 16) |> String.downcase()
            "X" -> Integer.to_string(trunc(to_float_num(val)), 16) |> String.upcase()
            "o" -> Integer.to_string(trunc(to_float_num(val)), 8)
            "s" ->
              s = to_string(val || "")
              if prec_s != "", do: String.slice(s, 0, String.to_integer(prec_s)), else: s
          end

        if width_s != "" do
          w = String.to_integer(width_s)
          pad_char = if String.contains?(flags, "0") and not String.contains?(flags, "-"), do: "0", else: " "
          if String.length(raw) < w do
            pad = String.duplicate(pad_char, w - String.length(raw))
            if String.contains?(flags, "-"), do: raw <> pad, else: pad <> raw
          else
            raw
          end
        else
          raw
        end

      _ ->
        to_string(val || "")
    end
  end
end
