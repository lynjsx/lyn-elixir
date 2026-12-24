defmodule Lyn.Http.Response do
  @moduledoc """
  Immutable HTTP response value object with strict H-08 header splitting defense
  (CR, LF, NUL rejected in every header name, header value, and Set-Cookie).
  Supports standard buffered bodies AND native BEAM SSE streaming (`stream_fn`).
  """

  alias Lyn.Http.Request
  alias Lyn.Routing.Redirect
  alias Lyn.State

  defstruct status: 200,
            headers: %{},
            cookies: [],
            body: "",
            stream_fn: nil

  def new(status, headers, body, opts \\ []) do
    validated = validate_headers!(headers)
    cookies = Keyword.get(opts, :cookies, []) |> Enum.map(&validate_header_val!("Set-Cookie", &1))

    %__MODULE__{
      status: status,
      headers: validated,
      cookies: cookies,
      body: to_string(body || ""),
      stream_fn: Keyword.get(opts, :stream_fn)
    }
  end

  def json(data, status \\ 200, headers \\ %{}) do
    defaults = %{
      "Content-Type" => "application/json; charset=utf-8",
      "Cache-Control" => "no-store",
      "X-Content-Type-Options" => "nosniff"
    }

    merged = merge_defaults(headers, defaults)
    body = JSON.encode!(normalize_json(data))
    new(status, merged, body)
  end

  def text(body, status \\ 200, headers \\ %{}) do
    make(body, "text/plain; charset=utf-8", status, headers)
  end

  def html(body, status \\ 200, headers \\ %{}) do
    make(body, "text/html; charset=utf-8", status, headers)
  end

  def make(body, content_type \\ "text/html; charset=utf-8", status \\ 200, headers \\ %{}) do
    defaults = %{
      "Content-Type" => content_type,
      "X-Content-Type-Options" => "nosniff"
    }

    merged = merge_defaults(headers, defaults)
    new(status, merged, body)
  end

  @doc """
  Sends the visitor to another address of this site. One of another site raises an `ArgumentError`, as `Lyn.Page.redirect/2`
  does, unless `external: true` says that this is meant: an address that came with the request (`?next=...`) could lead
  anywhere.

      Response.redirect("/thanks", 303)
      Response.redirect("https://checkout.example/pay", external: true)
  """
  def redirect(url, status \\ 302, headers \\ %{}, options \\ [])
  def redirect(url, options, _, _) when is_list(options), do: redirect(url, Keyword.get(options, :status, 302), Keyword.get(options, :headers, %{}), options)

  def redirect(url, status, headers, options) do
    redirect = Redirect.exception(url: url, status: status, external: options[:external] == true)
    request = State.pget(:lyn_req_current)
    Redirect.refuse_other_site!(redirect, request && Request.header(request, "host"))
    new(status, Map.put(headers, "Location", redirect.url), "")
  end

  def sse(stream_or_body, headers \\ %{}) do
    defaults = %{
      "Content-Type" => "text/event-stream; charset=utf-8",
      "Cache-Control" => "no-cache, no-store",
      "X-Accel-Buffering" => "no",
      "X-Content-Type-Options" => "nosniff"
    }

    merged = merge_defaults(headers, defaults)

    if is_function(stream_or_body, 1) do
      new(200, merged, "", stream_fn: stream_or_body)
    else
      new(200, merged, to_string(stream_or_body))
    end
  end

  def with_header(%__MODULE__{} = resp, name, value) do
    n = validate_header_name!(name)
    v = validate_header_val!(n, value)

    if String.downcase(n) == "set-cookie" do
      %{resp | cookies: resp.cookies ++ [v]}
    else
      %{resp | headers: Map.put(resp.headers, n, v)}
    end
  end

  def with_headers(%__MODULE__{} = resp, map) when is_map(map) do
    Enum.reduce(map, resp, fn {k, v}, acc -> with_header(acc, k, v) end)
  end

  def with_default_headers(%__MODULE__{} = resp, defaults) when is_map(defaults) do
    existing_lower = resp.headers |> Map.keys() |> Enum.map(&String.downcase/1) |> MapSet.new()

    Enum.reduce(defaults, resp, fn {k, v}, acc ->
      if MapSet.member?(existing_lower, String.downcase(to_string(k))) do
        acc
      else
        with_header(acc, k, v)
      end
    end)
  end

  def add_cookie(%__MODULE__{cookies: cs} = resp, cookie_val) when is_binary(cookie_val) do
    %{resp | cookies: cs ++ [validate_header_val!("Set-Cookie", cookie_val)]}
  end

  def header(%__MODULE__{headers: h}, name, default \\ nil) do
    low = String.downcase(to_string(name))

    Enum.find_value(h, default, fn {k, v} ->
      if String.downcase(k) == low, do: v
    end)
  end

  @doc """
  The headers as they are written, by name. A redirect's address goes out with every character outside of ASCII
  percent-encoded: cut to one byte, U+012F would be a slash and U+010A a line break. Other values are whole UTF-8.
  """
  def wire_headers(%__MODULE__{headers: headers}) do
    for {name, value} <- headers, into: %{} do
      {name, if(String.downcase(name) == "location", do: encoded_address(to_string(value)), else: validate_header_val!(name, value))}
    end
  end

  # (what is encoded already stays as it is)
  defp encoded_address(url), do: for(<<byte <- url>>, into: "", do: if(byte in 0x21..0x7E, do: <<byte>>, else: "%" <> Base.encode16(<<byte>>)))

  def validate_headers!(headers) when is_map(headers) or is_list(headers) do
    Enum.reduce(headers, %{}, fn {k, v}, acc ->
      n = validate_header_name!(k)
      val = validate_header_val!(n, v)
      Map.put(acc, n, val)
    end)
  end

  def validate_header_name!(name) do
    s = to_string(name)

    if String.contains?(s, ["\r", "\n", <<0>>]) or not Regex.match?(~r/^[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/, s) do
      raise ArgumentError, "Invalid HTTP response header name: #{inspect(s)}"
    end

    s
  end

  def validate_header_val!(name, val) do
    s = to_string(val)

    if String.contains?(s, ["\r", "\n", <<0>>]) do
      raise ArgumentError, "HTTP header '#{name}' contains forbidden CR/LF/NUL characters"
    end

    s
  end

  defp merge_defaults(headers, defaults) do
    h_map = Map.new(headers, fn {k, v} -> {to_string(k), to_string(v)} end)
    existing_lower = h_map |> Map.keys() |> Enum.map(&String.downcase/1) |> MapSet.new()

    Enum.reduce(defaults, h_map, fn {k, v}, acc ->
      if MapSet.member?(existing_lower, String.downcase(k)), do: acc, else: Map.put(acc, k, v)
    end)
  end

  defp normalize_json(%Lyn.Db.Model{} = rec), do: normalize_json(Lyn.Db.Model.to_map(rec))
  defp normalize_json(m) when is_map(m) and not is_struct(m), do: Map.new(m, fn {k, v} -> {to_string(k), normalize_json(v)} end)
  defp normalize_json(l) when is_list(l), do: Enum.map(l, &normalize_json/1)
  defp normalize_json(a) when is_atom(a) and a not in [nil, true, false], do: Atom.to_string(a)
  defp normalize_json(other), do: other
end
