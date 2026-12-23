defmodule Lyn.Runtime.Html do
  @moduledoc """
  Hardened HTML element/attribute/text serializer with exact parity to `runtime/lyn.js` (H-25).
  Blocks unsafe URL schemes (`javascript:`, `vbscript:`, non-image `data:`, `data:image/` on
  non-image attributes), checks `srcset` URL-by-URL, refuses dynamic `on*` and `srcdoc`.
  """

  alias Lyn.Runtime.{Handler, RawHtml}

  @void_tags MapSet.new(~w(area base br col embed hr img input link meta param source track wbr))
  @boolean_attrs MapSet.new(~w(disabled checked selected readonly required multiple hidden open autofocus novalidate))
  @string_booleans MapSet.new(~w(draggable spellcheck contenteditable))
  @url_attrs MapSet.new(["href", "xlink:href", "src", "action", "formaction", "poster", "cite", "srcset"])
  @image_attrs MapSet.new(["src", "poster", "srcset"])
  @safe_schemes MapSet.new(["http", "https", "mailto", "tel", "sms", "blob"])

  def escape(nil), do: ""
  def escape(true), do: "true"
  def escape(false), do: "false"

  def escape(val) when is_binary(val) do
    val
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
    |> String.replace("'", "&#039;")
  end

  def escape(val), do: val |> to_string() |> escape()

  def safe_url(url, attr \\ "href")

  def safe_url(url, attr) when is_binary(url) do
    attr_l = String.downcase(to_string(attr))

    if attr_l == "srcset" do
      entries = String.split(url, ",")

      all_safe? =
        Enum.all?(entries, fn entry ->
          trimmed = String.trim(entry)

          if trimmed == "" do
            true
          else
            [u | _] = String.split(trimmed, ~r/\s+/, parts: 2)
            safe_single_url?(u, "srcset")
          end
        end)

      if all_safe?, do: url, else: "about:blank"
    else
      if safe_single_url?(url, attr_l), do: url, else: "about:blank"
    end
  end

  def safe_url(nil, _attr), do: ""
  def safe_url(other, attr), do: safe_url(to_string(other), attr)

  defp safe_single_url?(url, attr_l) do
    # Strip ASCII whitespace and control characters before checking scheme (H-25)
    bare = Regex.replace(~r/[\x00-\x20\x7F]+/, url, "")
    lower = String.downcase(bare)

    cond do
      bare == "" ->
        true

      String.starts_with?(bare, ["#", "/", ".", "?"]) ->
        true

      true ->
        case Regex.run(~r/^([a-z][a-z0-9+.\-]*):/, lower) do
          nil ->
            # Relative path without scheme
            true

          [_, scheme] ->
            cond do
              MapSet.member?(@safe_schemes, scheme) ->
                true

              scheme == "data" and MapSet.member?(@image_attrs, attr_l) and
                  Regex.match?(~r/^data:image\/(png|jpe?g|gif|webp|avif|bmp|x-icon|vnd\.microsoft\.icon)[;,]/i, bare) ->
                true

              true ->
                false
            end
        end
    end
  end

  def element(tag, attrs \\ %{}, children \\ []) when is_binary(tag) do
    lower_tag = String.downcase(tag)
    attr_list = normalize_attr_list(attrs)

    # Extract special attrs: key, html, value (for textarea/select)
    {html_val, attr_list} = pop_attr(attr_list, "html")
    {_key_val, attr_list} = pop_attr(attr_list, "key")

    {select_or_ta_val, attr_list} =
      if lower_tag in ["textarea", "select"] do
        pop_attr(attr_list, "value")
      else
        {:none, attr_list}
      end

    attr_list =
      if html_val != :none do
        attr_list ++ [{"data-pe-html", true}]
      else
        attr_list
      end

    attrs_html =
      attr_list
      |> Enum.map(&render_attr/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("")

    if MapSet.member?(@void_tags, lower_tag) do
      RawHtml.new("<#{tag}#{attrs_html}>")
    else
      inner =
        cond do
          html_val != :none ->
            if is_nil(html_val), do: "", else: to_string(html_val)

          lower_tag == "textarea" and select_or_ta_val != :none ->
            # (true and false as the browser writes them)
            case(select_or_ta_val, do: (true -> "1"; false -> ""; value -> escape(value))) |> first_line()

          lower_tag == "select" and select_or_ta_val != :none ->
            raw = render_children(children)
            mark_selected_option(raw, to_string(select_or_ta_val || ""))

          lower_tag == "style" ->
            render_children(children) |> String.replace(~r/<\/style/i, "<\\/style")

          lower_tag == "textarea" ->
            children |> render_children() |> first_line()

          true ->
            render_children(children)
        end

      RawHtml.new("<#{tag}#{attrs_html}>#{inner}</#{tag}>")
    end
  end

  # Browsers leave out the first line break after <textarea>
  defp first_line(<<first, _::binary>> = text) when first in [?\n, ?\r], do: "\n" <> text
  defp first_line(text), do: text

  def fragment(children) do
    RawHtml.new(render_children(children))
  end

  def text(nil), do: ""
  def text(false), do: ""
  def text(true), do: ""
  def text(%RawHtml{html: html}), do: html
  def text(list) when is_list(list), do: render_children(list)
  def text(val), do: escape(val)

  def render_children(nil), do: ""
  def render_children(false), do: ""
  def render_children(true), do: ""
  def render_children(%RawHtml{html: html}), do: html
  def render_children(list) when is_list(list), do: Enum.map_join(list, "", &render_children/1)
  def render_children(val), do: escape(val)

  defp render_attr({_k, nil}), do: ""
  defp render_attr({_k, %Handler{}}), do: ""

  defp render_attr({raw_name, val}) do
    name =
      case to_string(raw_name) do
        "className" -> "class"
        "htmlFor" -> "for"
        other -> other
      end

    lower = String.downcase(name)

    cond do
      # H-25: Never emit dynamic on* event attrs or srcdoc
      String.starts_with?(lower, "on") or lower == "srcdoc" ->
        ""

      not Regex.match?(~r/^[A-Za-z_:][A-Za-z0-9_.\-:]*\z/, name) ->
        ""

      MapSet.member?(@boolean_attrs, lower) ->
        if truthy_attr?(val), do: " #{name}", else: ""

      MapSet.member?(@string_booleans, lower) or String.starts_with?(lower, "aria-") ->
        cond do
          val === true -> " #{name}=\"true\""
          val === false -> " #{name}=\"false\""
          true -> " #{name}=\"#{escape(val)}\""
        end

      lower == "style" and is_map(val) ->
        css =
          val
          |> Enum.reject(fn {_, v} -> is_nil(v) or v === false or v === "" end)
          |> Enum.map_join("", fn {k, v} ->
            prop = k |> to_string() |> css_escape()
            cval = v |> to_string() |> css_escape()
            "#{prop}:#{cval};"
          end)

        if css == "", do: "", else: " style=\"#{escape(css)}\""

      is_list(val) or is_map(val) ->
        tokens = token_list(val)
        if tokens == "", do: "", else: " #{name}=\"#{escape(tokens)}\""

      MapSet.member?(@url_attrs, lower) ->
        cleaned = safe_url(to_string(val), lower)
        " #{name}=\"#{escape(cleaned)}\""

      val === false ->
        ""

      val === true ->
        " #{name}"

      true ->
        " #{name}=\"#{escape(val)}\""
    end
  end

  defp css_escape(str) do
    str
    |> String.replace(";", "")
    |> String.replace("{", "")
    |> String.replace("}", "")
    |> String.replace("\r", "")
    |> String.replace("\n", "")
  end

  defp token_list(list) when is_list(list) do
    list
    |> Enum.filter(&truthy_attr?/1)
    |> Enum.map_join(" ", &to_string/1)
  end

  defp token_list(map) when is_map(map) do
    map
    |> Enum.filter(fn {_k, v} -> truthy_attr?(v) end)
    |> Enum.map_join(" ", fn {k, _v} -> to_string(k) end)
  end

  defp truthy_attr?(v), do: v not in [nil, false, "", 0]

  defp mark_selected_option(html, target) do
    escaped = escape(target)

    Regex.replace(~r/<option\b([^>]*)>/i, html, fn full, attrs ->
      case Regex.run(~r/\bvalue="([^"]*)"/i, attrs) do
        [_, val] when val == escaped ->
          if Regex.match?(~r/\bselected\b/i, attrs), do: full, else: "<option#{attrs} selected>"

        _ ->
          full
      end
    end)
  end

  defp normalize_attr_list(attrs) when is_list(attrs), do: Enum.map(attrs, fn {k, v} -> {to_string(k), v} end)
  defp normalize_attr_list(attrs) when is_map(attrs), do: Enum.map(attrs, fn {k, v} -> {to_string(k), v} end)

  defp pop_attr(list, name) do
    lower = String.downcase(name)

    case Enum.find(list, fn {k, _} -> String.downcase(k) == lower end) do
      nil -> {:none, list}
      {_, v} -> {v, Enum.reject(list, fn {k, _} -> String.downcase(k) == lower end)}
    end
  end
end
