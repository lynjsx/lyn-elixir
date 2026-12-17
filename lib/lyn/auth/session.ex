defmodule Lyn.Auth.Session do
  @moduledoc """
  Hardened server-side session manager (H-11, H-16):
  - CSPRNG 32-byte session IDs stored server-side in ETS with bounded lifetime.
  - Cookies carry `HttpOnly; Path=/; SameSite=Lax` and `Secure` in production / HTTPS
    (overridable via `SESSION_SECURE_COOKIE=false`).
  - `regenerate/0` rotates both session ID and CSRF token (invalidating old ID server-side).
  - `invalidate/0` destroys server-side session data and rotates ID.
  - Constant-time CSRF verification (`:crypto.hash_equals/2`) and one-time flash messages.
  """

  alias Lyn.Config.Env
  alias Lyn.State

  @ns :session
  @cookie_name "lyn_session"
  @default_ttl 86_400

  def cookie_name, do: State.get_global(@ns, :cookie_name, @cookie_name)
  def configure(opts \\ []) do
    if Keyword.has_key?(opts, :cookie_name), do: State.put_global(@ns, :cookie_name, opts[:cookie_name])
    if Keyword.has_key?(opts, :ttl), do: State.put_global(@ns, :ttl, opts[:ttl])
    if Keyword.has_key?(opts, :secure), do: State.put_global(@ns, :secure_override, opts[:secure])
    :ok
  end

  def secure_cookie(flag), do: State.put_global(@ns, :secure_override, flag)

  def is_secure?(req \\ nil) do
    case State.get_global(@ns, :secure_override, :unset) do
      flag when is_boolean(flag) ->
        flag

      _ ->
        case Env.get("SESSION_SECURE_COOKIE") do
          flag when is_boolean(flag) ->
            flag

          _ ->
            if Env.is_production?() do
              true
            else
              case req do
                %{headers: _} -> Lyn.Http.Request.secure?(req)
                _ -> false
              end
            end
        end
    end
  end

  @doc "Loads session state for the current request from incoming cookies."
  def load_from_request(req) do
    sid = Map.get(req.cookies || %{}, cookie_name())
    now = System.system_time(:second)

    case lookup_sid(sid, now) do
      {:ok, data} ->
        State.pput(:lyn_session_id, sid)
        State.pput(:lyn_session_data, data)
        State.pput(:lyn_session_dirty, false)

      :miss ->
        State.pdelete(:lyn_session_id)
        State.pput(:lyn_session_data, %{})
        State.pput(:lyn_session_dirty, false)
    end

    State.pput(:lyn_session_cookies, [])
    :ok
  end

  def start do
    case State.pget(:lyn_session_id) do
      nil ->
        sid = new_id()
        State.pput(:lyn_session_id, sid)
        State.pput(:lyn_session_data, State.pget(:lyn_session_data, %{}))
        State.pput(:lyn_session_dirty, true)
        persist_current()
        sid

      sid ->
        sid
    end
  end

  def id, do: State.pget(:lyn_session_id)

  def get(key, default \\ nil) do
    data = State.pget(:lyn_session_data, %{})
    Map.get(data, to_string(key), default)
  end

  def has?(key) do
    data = State.pget(:lyn_session_data, %{})
    Map.has_key?(data, to_string(key))
  end

  def put(key, value) do
    start()
    data = State.pget(:lyn_session_data, %{})
    State.pput(:lyn_session_data, Map.put(data, to_string(key), value))
    State.pput(:lyn_session_dirty, true)
    persist_current()
    :ok
  end

  def forget(key) do
    data = State.pget(:lyn_session_data, %{})
    State.pput(:lyn_session_data, Map.delete(data, to_string(key)))
    State.pput(:lyn_session_dirty, true)
    if id(), do: persist_current()
    :ok
  end

  def all, do: State.pget(:lyn_session_data, %{})

  def flash(key, value) do
    flashes = get("_lyn_flash", %{})
    put("_lyn_flash", Map.put(flashes, to_string(key), value))
  end

  def get_flash(key, default \\ nil) do
    flashes = get("_lyn_flash", %{})
    k = to_string(key)

    if Map.has_key?(flashes, k) do
      val = Map.get(flashes, k)
      put("_lyn_flash", Map.delete(flashes, k))
      val
    else
      default
    end
  end

  def csrf_token do
    case get("_lyn_csrf") do
      tok when is_binary(tok) and byte_size(tok) >= 32 ->
        tok

      _ ->
        tok = :crypto.strong_rand_bytes(32) |> Base.encode16(case: :lower)
        put("_lyn_csrf", tok)
        tok
    end
  end

  def verify_csrf(candidate) when is_binary(candidate) do
    expected = get("_lyn_csrf")

    is_binary(expected) and byte_size(expected) > 0 and
      byte_size(expected) == byte_size(candidate) and
      :crypto.hash_equals(expected, candidate)
  end

  def verify_csrf(_), do: false

  @doc "Rotates session ID (deleting old ID server-side) and rotates CSRF token."
  def regenerate do
    old_id = State.pget(:lyn_session_id)
    if old_id, do: :ets.delete(State.sessions_table(), old_id)

    new_sid = new_id()
    new_csrf = :crypto.strong_rand_bytes(32) |> Base.encode16(case: :lower)
    data = State.pget(:lyn_session_data, %{}) |> Map.put("_lyn_csrf", new_csrf)

    State.pput(:lyn_session_id, new_sid)
    State.pput(:lyn_session_data, data)
    State.pput(:lyn_session_dirty, true)
    persist_current()
    new_sid
  end

  @doc "Clears all session data, destroys old server-side session, and issues a fresh empty ID."
  def invalidate do
    old_id = State.pget(:lyn_session_id)
    if old_id, do: :ets.delete(State.sessions_table(), old_id)

    State.pput(:lyn_session_data, %{})
    new_sid = new_id()
    State.pput(:lyn_session_id, new_sid)
    State.pput(:lyn_session_dirty, true)
    persist_current()
    :ok
  end

  @doc "Returns `Set-Cookie` header value(s) to attach to the HTTP response if session changed."
  def response_cookies(req \\ nil) do
    extra = State.pget(:lyn_session_cookies, [])

    session_cookie =
      if State.pget(:lyn_session_dirty, false) and is_binary(id()) do
        persist_current()
        [format_cookie(cookie_name(), id(), secure: is_secure?(req), max_age: ttl())]
      else
        []
      end

    session_cookie ++ extra
  end

  def queue_cookie(cookie_header) when is_binary(cookie_header) do
    existing = State.pget(:lyn_session_cookies, [])
    State.pput(:lyn_session_cookies, existing ++ [cookie_header])
  end

  def format_cookie(name, value, opts \\ []) do
    path = Keyword.get(opts, :path, "/")
    http_only = Keyword.get(opts, :http_only, true)
    same_site = Keyword.get(opts, :same_site, "Lax")
    secure = Keyword.get(opts, :secure, false)
    max_age = Keyword.get(opts, :max_age)

    parts = ["#{name}=#{value}", "Path=#{path}"]
    parts = if max_age != nil, do: parts ++ ["Max-Age=#{max_age}"], else: parts
    parts = if http_only, do: parts ++ ["HttpOnly"], else: parts
    parts = if same_site, do: parts ++ ["SameSite=#{same_site}"], else: parts
    parts = if secure, do: parts ++ ["Secure"], else: parts
    Enum.join(parts, "; ")
  end

  def exists_server_side?(sid) when is_binary(sid) do
    match?({:ok, _}, lookup_sid(sid, System.system_time(:second)))
  end

  def reset do
    State.clear_global(@ns)
    :ets.delete_all_objects(State.sessions_table())
    State.pdelete(:lyn_session_id)
    State.pdelete(:lyn_session_data)
    State.pdelete(:lyn_session_dirty)
    State.pdelete(:lyn_session_cookies)
    :ok
  end

  defp persist_current do
    if sid = State.pget(:lyn_session_id) do
      exp = System.system_time(:second) + ttl()
      data = State.pget(:lyn_session_data, %{})
      :ets.insert(State.sessions_table(), {sid, data, exp})
    end
  end

  defp lookup_sid(nil, _now), do: :miss
  defp lookup_sid("", _now), do: :miss

  defp lookup_sid(sid, now) do
    case :ets.lookup(State.sessions_table(), sid) do
      [{^sid, data, exp}] when exp >= now ->
        {:ok, data}

      [{^sid, _data, _exp}] ->
        :ets.delete(State.sessions_table(), sid)
        :miss

      [] ->
        :miss
    end
  end

  defp ttl, do: State.get_global(@ns, :ttl, @default_ttl)

  defp new_id do
    :crypto.strong_rand_bytes(32) |> Base.encode16(case: :lower)
  end
end
