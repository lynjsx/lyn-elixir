defmodule Lyn.Auth.Session do
  @moduledoc """
  Hardened server-side session manager (H-11, H-16):
  - CSPRNG 32-byte session IDs. The server keeps the data under a hash of the ID, for a bounded time, in memory, in the
    database or in Redis (see `Lyn.Auth.Store`).
  - Cookies carry `HttpOnly; Path=/; SameSite=Lax` and `Secure` in production / HTTPS
    (overridable via `SESSION_SECURE_COOKIE=false`).
  - `regenerate/0` rotates both session ID and CSRF token (invalidating old ID server-side).
  - `invalidate/0` destroys server-side session data and rotates ID.
  - Constant-time CSRF verification (`:crypto.hash_equals/2`) and one-time flash messages.
  """

  alias Lyn.Auth.{SessionStore, Store}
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

  @doc "Keeps sessions in a store of your own: a struct whose module has the functions of `Lyn.Auth.SessionStore`."
  def use_store(store) when is_struct(store), do: State.put_global(@ns, :store, store)

  @doc "The store in use."
  def store do
    State.get_global(@ns, :store) ||
      case Store.place() do
        :memory -> %SessionStore.Memory{}
        {:database, connection} -> %SessionStore.Database{connection: connection}
        {:redis, url, prefix} -> %SessionStore.Redis{url: url, prefix: prefix}
      end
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

  @doc "Takes the session of the request's cookie. The store is asked when something wants to know what is in it."
  def load_from_request(req) do
    State.pput(:lyn_session_cookie, Map.get(req.cookies || %{}, cookie_name()))
    for key <- [:lyn_session_id, :lyn_session_data, :lyn_session_new, :lyn_session_ended, :lyn_session_gone], do: State.pdelete(key)
    State.pput(:lyn_session_dirty, false)
    State.pput(:lyn_session_cookies, [])
    :ok
  end

  def start do
    data = data()

    cond do
      sid = State.pget(:lyn_session_id) ->
        sid

      # Somebody signed out while this request was running: it doesn't get a new session for what it still does
      State.pget(:lyn_session_ended, false) ->
        nil

      true ->
        sid = new_id()
        State.pput(:lyn_session_id, sid)
        State.pput(:lyn_session_new, true)
        changed(data)
        sid
    end
  end

  def id do
    _ = data()
    State.pget(:lyn_session_id)
  end

  def get(key, default \\ nil), do: Map.get(data(), to_string(key), default)
  def has?(key), do: Map.has_key?(data(), to_string(key))

  @doc "Keeps a value. Outside of memory sessions are JSON: a map comes back with string keys, an atom as text."
  def put(key, value) do
    start()
    changed(Map.put(data(), to_string(key), as_stored(value)))
    :ok
  end

  def forget(key) do
    changed(Map.delete(data(), to_string(key)))
    :ok
  end

  def all, do: data()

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
    data = data()
    renew(Map.put(data, "_lyn_csrf", :crypto.strong_rand_bytes(32) |> Base.encode16(case: :lower)))
  end

  @doc "Clears all session data, destroys old server-side session, and issues a fresh empty ID."
  def invalidate do
    _ = data()
    renew(%{})
    :ok
  end

  defp renew(data) do
    if old = State.pget(:lyn_session_id) do
      if not State.pget(:lyn_session_new, false), do: State.pput(:lyn_session_gone, [old | State.pget(:lyn_session_gone, [])])
      delete(old)
    end

    sid = new_id()
    State.pput(:lyn_session_id, sid)
    State.pput(:lyn_session_new, true)
    State.pdelete(:lyn_session_ended)
    changed(data)
    sid
  end

  @doc "Returns `Set-Cookie` header value(s) to attach to the HTTP response if session changed."
  def response_cookies(req \\ nil) do
    save()
    extra = State.pget(:lyn_session_cookies, [])

    session_cookie =
      if State.pget(:lyn_session_changed, false) and is_binary(State.pget(:lyn_session_id)) do
        [format_cookie(cookie_name(), State.pget(:lyn_session_id), secure: is_secure?(req), max_age: ttl())]
      else
        []
      end

    session_cookie ++ extra
  end

  @doc """
  Writes what changed to the store. Lyn does it at the end of a request; call it yourself in code that runs without one.
  """
  def save do
    # A transaction that was undone may have brought back a session that was ended in it
    Enum.each(State.pget(:lyn_session_gone, []), &delete/1)
    State.pdelete(:lyn_session_gone)
    if State.pget(:lyn_session_dirty, false), do: write()
    :ok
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

  def exists_server_side?(sid) when is_binary(sid), do: match?({:ok, _}, lookup(sid))

  def reset do
    State.clear_global(@ns)
    :ets.delete_all_objects(State.sessions_table())
    reset_request()
  end

  @doc false
  def reset_request, do: Enum.each(State.session_keys(), &State.pdelete/1)

  # The data of this request's session, which is read from the store once
  defp data do
    case State.pget(:lyn_session_data) do
      nil ->
        sid = State.pget(:lyn_session_cookie)

        data =
          case lookup(sid) do
            {:ok, data} ->
              State.pput(:lyn_session_id, sid)
              data

            :miss ->
              %{}
          end

        State.pput(:lyn_session_data, data)

      data ->
        data
    end
  end

  defp changed(data) do
    State.pput(:lyn_session_data, data)

    if State.pget(:lyn_session_id) do
      State.pput(:lyn_session_dirty, true)
      # In memory at once, as it costs nothing; a database gets one write for a request
      if memory?(), do: write()
    end
  end

  defp write do
    sid = State.pget(:lyn_session_id)
    store = %module{} = store()
    until = System.system_time(:second) + ttl()
    data = State.pget(:lyn_session_data, %{})

    if State.pget(:lyn_session_new, false) do
      module.create(store, Store.hash(sid), data, until)
      State.pdelete(:lyn_session_new)
      written()
    else
      if module.update(store, Store.hash(sid), data, until), do: written(), else: ended()
    end
  end

  defp written do
    State.pput(:lyn_session_dirty, false)
    State.pput(:lyn_session_changed, true)
  end

  # Another request signed out, or signed in again, which gave the session a new id: writing this one would bring it back
  defp ended do
    Enum.each([:lyn_session_id, :lyn_session_changed], &State.pdelete/1)
    State.pput(:lyn_session_dirty, false)
    State.pput(:lyn_session_data, %{})
    State.pput(:lyn_session_ended, true)
  end

  defp delete(sid) do
    store = %module{} = store()
    module.delete(store, Store.hash(sid))
  end

  # (an id that Lyn didn't make isn't worth a question to the store)
  defp lookup(sid) when is_binary(sid) and byte_size(sid) == 64 do
    store = %module{} = store()
    module.read(store, Store.hash(sid), System.system_time(:second))
  end

  defp lookup(_), do: :miss

  defp memory?, do: is_struct(store(), SessionStore.Memory)

  defp as_stored(value) do
    if memory?(), do: value, else: value |> JSON.encode!() |> JSON.decode!()
  end

  defp ttl, do: State.get_global(@ns, :ttl, @default_ttl)

  defp new_id do
    :crypto.strong_rand_bytes(32) |> Base.encode16(case: :lower)
  end
end
