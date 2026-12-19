defmodule Lyn.Testing.TestResponse do
  @moduledoc "Fluent HTTP/RPC assertion wrapper returned by `Lyn.Testing.AppTester`."

  alias Lyn.Http.Response

  defstruct [:response]

  def new(%Response{} = r), do: %__MODULE__{response: r}
  def status(%__MODULE__{response: r}), do: r.status
  def body(%__MODULE__{response: r}), do: r.body
  def header(%__MODULE__{response: r}, name), do: Response.header(r, name)
  def cookies(%__MODULE__{response: r}), do: r.cookies

  def json(%__MODULE__{response: r}) do
    case JSON.decode(r.body) do
      {:ok, v} -> v
      _ -> nil
    end
  end

  def assert_status!(%__MODULE__{response: r} = tr, expected) do
    if r.status != expected do
      raise RuntimeError, "Expected HTTP #{expected}, got #{r.status}. Body: #{String.slice(r.body, 0, 300)}"
    end

    tr
  end

  def assert_ok!(tr), do: assert_status!(tr, 200)

  def assert_see!(%__MODULE__{response: r} = tr, needle) when is_binary(needle) do
    unless String.contains?(r.body, needle) do
      raise RuntimeError, "Expected response body to contain #{inspect(needle)}"
    end

    tr
  end

  def assert_dont_see!(%__MODULE__{response: r} = tr, needle) when is_binary(needle) do
    if String.contains?(r.body, needle) do
      raise RuntimeError, "Expected response body NOT to contain #{inspect(needle)}"
    end

    tr
  end

  def assert_header!(%__MODULE__{response: r} = tr, name, expected \\ nil) do
    val = Response.header(r, name)

    cond do
      is_nil(val) -> raise RuntimeError, "Expected header '#{name}' to be present"
      expected != nil and val != expected -> raise RuntimeError, "Expected header '#{name}' to be #{inspect(expected)}, got #{inspect(val)}"
      true -> tr
    end
  end

  def assert_redirect!(%__MODULE__{response: r} = tr, expected_location \\ nil) do
    if r.status not in [301, 302, 303, 307, 308] do
      raise RuntimeError, "Expected redirect status, got #{r.status}"
    end

    loc = Response.header(r, "location")

    if expected_location != nil and loc != expected_location do
      raise RuntimeError, "Expected redirect to #{inspect(expected_location)}, got #{inspect(loc)}"
    end

    tr
  end

  def assert_json!(%__MODULE__{} = tr, subset) when is_map(subset) do
    data = json(tr) || raise(RuntimeError, "Response body is not valid JSON")

    Enum.each(subset, fn {k, v} ->
      ks = to_string(k)

      if Map.get(data, ks) != v do
        raise RuntimeError, "Expected JSON key '#{ks}' to equal #{inspect(v)}, got #{inspect(Map.get(data, ks))}"
      end
    end)

    tr
  end
end

defmodule Lyn.Testing.AppTester do
  @moduledoc "In-process HTTP, RPC, multipart upload, and authenticated user test client."

  alias Lyn.Auth
  alias Lyn.Auth.Session
  alias Lyn.Http.{App, Request, UploadedFile}
  alias Lyn.Testing.TestResponse

  defstruct app: nil,
            headers: %{"host" => "127.0.0.1"},
            cookies: %{},
            ip: "127.0.0.1",
            user: nil

  def new(%App{} = app), do: %__MODULE__{app: app}

  def with_header(%__MODULE__{} = t, k, v), do: %{t | headers: Map.put(t.headers, String.downcase(to_string(k)), to_string(v))}
  def with_cookie(%__MODULE__{} = t, k, v), do: %{t | cookies: Map.put(t.cookies, to_string(k), to_string(v))}
  def with_ip(%__MODULE__{} = t, ip), do: %{t | ip: to_string(ip)}
  def acting_as(%__MODULE__{} = t, user), do: %{t | user: user}

  def get(t, uri, headers \\ %{}), do: request(t, "GET", uri, "", headers)
  def delete(t, uri, headers \\ %{}), do: request(t, "DELETE", uri, "", headers)

  def post(t, uri, data \\ %{}, headers \\ %{}) do
    {body, h} = encode_body(data, headers)
    request(t, "POST", uri, body, h)
  end

  def put(t, uri, data \\ %{}, headers \\ %{}) do
    {body, h} = encode_body(data, headers)
    request(t, "PUT", uri, body, h)
  end

  def patch(t, uri, data \\ %{}, headers \\ %{}) do
    {body, h} = encode_body(data, headers)
    request(t, "PATCH", uri, body, h)
  end

  def rpc(t, fn_name, args \\ [], headers \\ %{}) do
    h =
      Map.merge(
        %{"content-type" => "application/json", "accept" => "application/json", "x-lyn-rpc" => "1"},
        Map.new(headers, fn {k, v} -> {String.downcase(to_string(k)), to_string(v)} end)
      )

    request(t, "POST", t.app.rpc_path, JSON.encode!(%{"fn" => fn_name, "args" => args}), h)
  end

  @doc """
  Asks for what happened in `channels` after event number `since`, as a browser with `live()` does. The answer is JSON:
  `events` and the `cursor` for the next time; 403 when one of the channels isn't open to this visitor.
  """
  def live(t, channels, since \\ 0, headers \\ %{}) do
    get(t, "/_lyn/live?" <> URI.encode_query(%{"channels" => channels |> List.wrap() |> Enum.join(","), "since" => since}), headers)
  end

  def post_multipart(t, uri, fields \\ %{}, files \\ %{}, headers \\ %{}) do
    boundary = "LynBoundary" <> (:crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower))

    field_parts =
      Enum.map(fields, fn {k, v} ->
        "--#{boundary}\r\nContent-Disposition: form-data; name=\"#{k}\"\r\n\r\n#{v}\r\n"
      end)

    file_parts =
      Enum.map(files, fn {k, %UploadedFile{} = f} ->
        "--#{boundary}\r\nContent-Disposition: form-data; name=\"#{k}\"; filename=\"#{f.name}\"\r\nContent-Type: #{f.mime_type}\r\n\r\n#{UploadedFile.contents(f)}\r\n"
      end)

    body = Enum.join(field_parts ++ file_parts, "") <> "--#{boundary}--\r\n"
    h = Map.put(headers, "content-type", "multipart/form-data; boundary=#{boundary}")
    request(t, "POST", uri, body, h)
  end

  def request(%__MODULE__{} = t, method, uri, body \\ "", extra_headers \\ %{}) do
    hdrs =
      t.headers
      |> Map.merge(Map.new(extra_headers, fn {k, v} -> {String.downcase(to_string(k)), to_string(v)} end))

    cookies =
      if t.user != nil do
        Lyn.State.reset_request_state()
        Auth.login(t.user)
        Session.save()
        Map.put(t.cookies, Session.cookie_name(), Session.id())
      else
        t.cookies
      end

    req = Request.new(method: method, uri: uri, headers: hdrs, cookies: cookies, body: body, raw_peer: t.ip, ip: t.ip)
    resp = App.handle(t.app, req)
    TestResponse.new(resp)
  end

  defp encode_body(data, headers) when is_binary(data), do: {data, headers}

  defp encode_body(data, headers) when is_map(data) do
    h = Map.put_new(headers, "content-type", "application/json")
    {JSON.encode!(data), h}
  end
end

defmodule Lyn.Testing.BrowserSession do
  @moduledoc "Headless Chrome DevTools Protocol (CDP) E2E testing harness."

  defstruct [:chrome_bin, :port, :base_url]

  def find_chrome do
    candidates = [
      System.get_env("CHROME_BIN"),
      "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
      "/Applications/Chromium.app/Contents/MacOS/Chromium",
      System.find_executable("google-chrome"),
      System.find_executable("chromium"),
      System.find_executable("chromium-browser")
    ]

    Enum.find(candidates, fn p -> is_binary(p) and p != "" and File.exists?(p) end)
  end

  def available?, do: find_chrome() != nil
end
