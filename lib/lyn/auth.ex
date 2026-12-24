defmodule Lyn.Auth do
  @moduledoc """
  Full-stack authentication facade (H-03, H-11, H-13, H-15, H-16, H-17):
  - PBKDF2-HMAC-SHA256 (600,000 iterations) via native Erlang `:crypto.pbkdf2_hmac/5`,
    bounded iteration verification, constant-time compare, timing-safe dummy hash on unknown users,
    and transparent rehash-on-login.
  - Session auth + impersonation + custom gates delegating to `Lyn.Permissions`.
  - Compact 2-part HMAC-SHA256 stateless tokens with `typ`, `aud`, `exp`, `nbf`, `iat`, `iatu`, `jti`,
    30s clock leeway, and per-token / per-user revocation store.
  """

  alias Lyn.Auth.{FileTokenRevocations, Session}
  alias Lyn.Config.Env
  alias Lyn.Db
  alias Lyn.Db.Query
  alias Lyn.Runtime.RpcError
  alias Lyn.State

  @ns :auth
  @token_generic "token"
  @token_access "access"
  @token_service "service"
  @clock_leeway 30

  @pbkdf2_iterations 600_000
  @pbkdf2_min_iter 100_000
  @pbkdf2_max_iter 2_000_000
  @pbkdf2_key_len 32

  def token_generic, do: @token_generic
  def token_access, do: @token_access
  def token_service, do: @token_service
  def clock_leeway, do: @clock_leeway

  def configure(opts \\ []) do
    Enum.each(opts, fn {k, v} ->
      State.put_global(@ns, k, v)
    end)

    :ok
  end

  @doc """
  Where sessions, rate limits and used one-time tokens are kept: `:memory` (the default), `:database`,
  `{:database, "connection"}` or `{:redis, "redis://..."}`. `SESSION_STORE` in the environment says the same.
  """
  def keep_in(where), do: Lyn.Auth.Store.keep_in(where)

  def table_name, do: State.get_global(@ns, :table, "users")
  def id_column, do: State.get_global(@ns, :id_column, "id")

  @doc """
  The id of an account. One that has the configured id column has no other id, not even when that is empty and the table also
  has a column `id`: that may be the id of someone else here.
  """
  def id_of(user) when is_map(user) do
    column = id_column()
    if is_map_key(user, column), do: user[column], else: user["id"] || user["sub"]
  end

  def password_column, do: State.get_global(@ns, :password_column, "password")
  def login_redirect, do: State.get_global(@ns, :login_redirect, "/login")

  @doc "Where the app of these routes has its sign-in: what `configure(login_redirect: ...)` says, else `/login` when it has that, or nil."
  def login_page(routes) do
    State.get_global(@ns, :login_redirect) || if(Enum.any?(routes.pages ++ routes.endpoints, &(&1.path == "/login")), do: "/login")
  end

  # --- Password Hashing (H-15, H-16)
  @doc "Hashes a password with PBKDF2-HMAC-SHA256 (600,000 iterations, 16-byte CSPRNG salt)."
  def hash(password, opts \\ []) when is_binary(password) do
    iters = Keyword.get(opts, :iterations, State.get_global(@ns, :pbkdf2_iterations, @pbkdf2_iterations))
    salt = :crypto.strong_rand_bytes(16)
    dk = :crypto.pbkdf2_hmac(:sha256, password, salt, iters, @pbkdf2_key_len)
    "$lyn-pbkdf2-sha256$#{iters}$#{Base.url_encode64(salt, padding: false)}$#{Base.url_encode64(dk, padding: false)}"
  end

  @doc "Verifies a password against a stored PBKDF2 hash in constant time with bounded iteration check."
  def verify(password, stored_hash) when is_binary(password) and is_binary(stored_hash) do
    case String.split(stored_hash, "$", trim: true) do
      ["lyn-pbkdf2-sha256", iter_str, salt_b64, dk_b64] ->
        with {iters, ""} <- Integer.parse(iter_str),
             true <- iters >= @pbkdf2_min_iter and iters <= @pbkdf2_max_iter,
             {:ok, salt} <- Base.url_decode64(salt_b64, padding: false),
             {:ok, expected} <- Base.url_decode64(dk_b64, padding: false),
             true <- byte_size(expected) == @pbkdf2_key_len do
          computed = :crypto.pbkdf2_hmac(:sha256, password, salt, iters, @pbkdf2_key_len)
          :crypto.hash_equals(computed, expected)
        else
          _ -> false
        end

      _ ->
        false
    end
  end

  def verify(_, _), do: false

  @doc "False, after as long as checking a password takes: for an account that isn't there, which nobody should find out by the clock."
  def verify_nobody(password) when is_binary(password) do
    _ = verify(password, dummy_hash())
    false
  end

  def needs_rehash?(stored_hash) when is_binary(stored_hash) do
    target = State.get_global(@ns, :pbkdf2_iterations, @pbkdf2_iterations)

    case String.split(stored_hash, "$", trim: true) do
      ["lyn-pbkdf2-sha256", iter_str, _, _] ->
        case Integer.parse(iter_str) do
          {^target, ""} -> false
          _ -> true
        end

      _ ->
        true
    end
  end

  def needs_rehash?(_), do: true

  defp dummy_hash do
    case State.get_global(@ns, :dummy_hash) do
      nil ->
        h = hash(:crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower))
        State.put_global(@ns, :dummy_hash, h)
        h

      h ->
        h
    end
  end

  @doc """
  Attempts credential login against the configured `users` table with timing-safe dummy hash
  for unknown accounts and transparent rehash-on-login.
  """
  def attempt(credentials) when is_map(credentials) do
    pw_col = password_column()
    creds = Map.new(credentials, fn {k, v} -> {to_string(k), v} end)
    password = Map.get(creds, pw_col)
    criteria = Map.delete(creds, pw_col)

    if not is_binary(password) or password == "" or map_size(criteria) == 0 do
      false
    else
      q =
        Enum.reduce(criteria, Db.table(table_name()), fn {k, v}, acc ->
          Query.where(acc, k, v)
        end)

      row = Query.first(q)

      case row do
        %{^pw_col => stored} when is_binary(stored) and stored != "" ->
          if verify(password, stored) do
            if needs_rehash?(stored) do
              try do
                Db.table(table_name())
                |> Query.where(id_column(), Map.get(row, id_column()))
                |> Query.update(%{pw_col => hash(password)})
              rescue
                _ -> :ok
              end
            end

            login(row)
            true
          else
            false
          end

        _ ->
          verify_nobody(password)
      end
    end
  end

  def login(user) when is_map(user) do
    clean = strip_password(user)
    uid = id_of(clean)
    Session.regenerate()
    Session.put("_lyn_auth_id", uid)
    State.pput(:lyn_auth_user, clean)
    State.pput(:lyn_auth_user_loaded, true)
    if Code.ensure_loaded?(Lyn.Permissions), do: Lyn.Permissions.clear_cache()
    clean
  end

  def logout do
    # A token is only looked at when somebody asks for the user, which nobody may have done yet
    _ = user()

    if jti = State.pget(:lyn_auth_stateless_jti) do
      {id_val, exp, secret} = jti
      revoke_token(id_val, exp, secret)
      State.pdelete(:lyn_auth_stateless_jti)
    end

    if cookie_name = State.pget(:lyn_auth_stateless_cookie) do
      Session.queue_cookie(
        Session.format_cookie(cookie_name, "", max_age: 0, http_only: true, same_site: "Lax", secure: Session.is_secure?())
      )

      State.pdelete(:lyn_auth_stateless_cookie)
    end

    State.pdelete(:lyn_auth_user)
    State.pdelete(:lyn_auth_user_loaded)
    State.pdelete(:lyn_auth_propagated)
    Session.invalidate()
    if Code.ensure_loaded?(Lyn.Permissions), do: Lyn.Permissions.clear_cache()
    :ok
  end

  def set_propagated_user(user) do
    if is_nil(user) do
      State.pdelete(:lyn_auth_propagated)
    else
      State.pput(:lyn_auth_propagated, strip_password(user))
    end

    :ok
  end

  @doc "Makes `user` the one who is asking, until this request ends. Nothing is written to the session."
  def act_as(user) when is_map(user) do
    State.pdelete(:lyn_auth_propagated)
    State.pput(:lyn_auth_user, strip_password(user))
    State.pput(:lyn_auth_user_loaded, true)
    if Code.ensure_loaded?(Lyn.Permissions), do: Lyn.Permissions.clear_cache()
    :ok
  end

  def user do
    cond do
      prop = State.pget(:lyn_auth_propagated) ->
        prop

      State.pget(:lyn_auth_user_loaded, false) ->
        State.pget(:lyn_auth_user)

      true ->
        resolved = resolve_current_user()
        clean = if is_map(resolved), do: strip_password(resolved), else: nil
        State.pput(:lyn_auth_user, clean)
        State.pput(:lyn_auth_user_loaded, true)
        clean
    end
  end

  defp resolve_current_user do
    cond do
      resolver = State.get_global(@ns, :current_user_resolver) ->
        resolver.()

      uid = Session.get("_lyn_auth_id") ->
        cond do
          user_res = State.get_global(@ns, :user_resolver) ->
            user_res.(uid)

          Db.has_connection?() ->
            try do
              Db.table(table_name()) |> Query.find(uid, id_column())
            rescue
              _ -> %{id_column() => uid}
            end

          true ->
            %{id_column() => uid}
        end

      true ->
        nil
    end
  end

  def check?, do: user() != nil
  def guest?, do: not check?()

  def id do
    case user() do
      %{} = u -> id_of(u)
      _ -> nil
    end
  end

  def clear_cache do
    State.pdelete(:lyn_auth_user)
    State.pdelete(:lyn_auth_user_loaded)
    :ok
  end

  # --- Gates & Authorization (H-13)
  def define_gate(ability, callback) when is_function(callback) do
    gates = State.get_global(@ns, :gates, %{})
    State.put_global(@ns, :gates, Map.put(gates, to_string(ability), callback))
  end

  @doc "Whether `define_gate/2` was called for the ability."
  def gate?(ability), do: is_map_key(State.get_global(@ns, :gates, %{}), to_string(ability))

  def can?(ability, args \\ []), do: user_can?(user(), ability, args)

  @doc "Like `can?/2`, for a user who isn't the one signed in to this request."
  def user_can?(user, ability, args \\ []) do
    case user do
      nil ->
        false

      u ->
        ab = to_string(ability)
        gates = State.get_global(@ns, :gates, %{})

        case Map.get(gates, ab) do
          cb when is_function(cb) ->
            res =
              case :erlang.fun_info(cb, :arity) do
                {:arity, 1} -> cb.(u)
                {:arity, 2} -> cb.(u, List.first(args))
                _ -> apply(cb, [u | args])
              end

            res === true

          nil ->
            if args == [] and Code.ensure_loaded?(Lyn.Permissions) do
              Lyn.Permissions.allowed?(ab, u)
            else
              false
            end
        end
    end
  end

  def authorize!(ability \\ nil, args \\ []) do
    if guest?() do
      raise RpcError.new("Unauthenticated", 401)
    end

    if ability != nil and not can?(ability, args) do
      raise RpcError.new("Forbidden", 403)
    end

    :ok
  end

  # --- Stateless HMAC-SHA256 Tokens (H-03, H-16, H-17)
  def issue_token(payload, opts \\ []) when is_map(payload) do
    ttl = max(1, Keyword.get(opts, :ttl, 3600))
    secret = resolve_secret!(Keyword.get(opts, :secret))
    type = Keyword.get(opts, :type, @token_generic) |> to_string()
    audience = Keyword.get(opts, :audience)

    now_sec = System.system_time(:second)
    now_us = System.system_time(:microsecond)

    str_payload = Map.new(payload, fn {k, v} -> {to_string(k), v} end)
    iat = Map.get(str_payload, "iat", now_sec)

    iatu =
      cond do
        Map.has_key?(str_payload, "iatu") -> str_payload["iatu"]
        Map.has_key?(str_payload, "iat") -> iat * 1_000_000
        true -> now_us
      end

    claims =
      str_payload
      |> Map.put_new("iat", iat)
      |> Map.put("iatu", iatu)
      |> Map.put_new("exp", iat + ttl)
      |> Map.put_new("jti", :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower))
      |> Map.put("typ", type)

    claims =
      if audience != nil do
        Map.put(claims, "aud", to_string(audience))
      else
        Map.delete(claims, "aud")
      end

    b64_payload = JSON.encode!(claims) |> Base.url_encode64(padding: false)
    sig = :crypto.mac(:hmac, :sha256, secret, b64_payload) |> Base.url_encode64(padding: false)
    "#{b64_payload}.#{sig}"
  end

  def verify_token(token, opts \\ [])

  def verify_token(token, opts) when is_binary(token) do
    secret = resolve_secret!(Keyword.get(opts, :secret))
    expected_type = Keyword.get(opts, :type, @token_generic) |> to_string()
    expected_aud = Keyword.get(opts, :audience)
    leeway = Keyword.get(opts, :leeway, @clock_leeway)
    check_revoked = Keyword.get(opts, :check_revoked, true)

    with [b64_payload, b64_sig] <- String.split(token, "."),
         {:ok, sig_bytes} <- Base.url_decode64(b64_sig, padding: false),
         expected_sig = :crypto.mac(:hmac, :sha256, secret, b64_payload),
         true <- byte_size(sig_bytes) == byte_size(expected_sig) and :crypto.hash_equals(sig_bytes, expected_sig),
         {:ok, json_bytes} <- Base.url_decode64(b64_payload, padding: false),
         {:ok, data} when is_map(data) <- JSON.decode(json_bytes),
         true <- claims_valid?(data, expected_type, expected_aud, leeway),
         false <- check_revoked and revoked?(data, secret) do
      data
    else
      _ -> nil
    end
  end

  def verify_token(_, _), do: nil

  defp claims_valid?(data, expected_type, expected_aud, leeway) do
    now = System.system_time(:second)
    exp = Map.get(data, "exp")
    nbf = Map.get(data, "nbf")
    iat = Map.get(data, "iat")

    typ_ok? = Map.get(data, "typ") === expected_type

    aud_ok? =
      case expected_aud do
        nil -> not Map.has_key?(data, "aud")
        aud -> Map.get(data, "aud") === to_string(aud)
      end

    exp_ok? = is_integer(exp) and exp + leeway >= now
    nbf_ok? = is_nil(nbf) or (is_integer(nbf) and nbf - leeway <= now)
    iat_ok? = is_nil(iat) or (is_integer(iat) and iat - leeway <= now)

    typ_ok? and aud_ok? and exp_ok? and nbf_ok? and iat_ok?
  end

  def use_stateless_token(opts \\ []) do
    cookie_name = Keyword.get(opts, :cookie_name, "lyn_token")
    secret = Keyword.get(opts, :secret)

    State.put_global(@ns, :current_user_resolver, fn ->
      req = State.pget(:lyn_req_current)

      token =
        cond do
          req && is_binary(Map.get(req.cookies, cookie_name)) ->
            State.pput(:lyn_auth_stateless_cookie, cookie_name)
            Map.get(req.cookies, cookie_name)

          req ->
            Lyn.Http.Request.bearer_token(req)

          true ->
            nil
        end

      case token do
        nil ->
          nil

        tok ->
          case verify_token(tok, secret: secret, type: @token_access, check_revoked: true) do
            nil ->
              nil

            claims ->
              if jti = claims["jti"] do
                State.pput(:lyn_auth_stateless_jti, {jti, claims["exp"] || System.system_time(:second) + 60, secret})
              end

              claims
          end
      end
    end)

    :ok
  end

  # --- Token Revocations
  def use_revocation_store(store) do
    State.put_global(@ns, :revocation_store, store)
    :ok
  end

  def revoke_token(jti, expires_at, secret \\ nil) when is_binary(jti) and is_integer(expires_at) do
    now = System.system_time(:second)
    until_ts = expires_at + @clock_leeway

    if until_ts >= now do
      store_revocation(resolve_revocation_store(secret), "jti:#{jti}", 1, until_ts)
    end

    :ok
  end

  def revoke_user_tokens(user_id, longest_ttl \\ 7 * 86_400, secret \\ nil) do
    now_s = System.system_time(:second)
    now_us = System.system_time(:microsecond)
    until_ts = now_s + max(1, trunc(longest_ttl)) + @clock_leeway
    store_revocation(resolve_revocation_store(secret), "sub:#{user_id}", now_us, until_ts)
    :ok
  end

  defp revoked?(claims, secret) do
    store = resolve_revocation_store(secret)
    jti = Map.get(claims, "jti")
    sub = Map.get(claims, "sub") || Map.get(claims, id_column())

    jti_revoked? = is_binary(jti) and get_revocation(store, "jti:#{jti}") != nil

    sub_revoked? =
      if sub != nil do
        case get_revocation(store, "sub:#{sub}") do
          nil ->
            false

          cutoff_us when is_integer(cutoff_us) ->
            issued_us =
              cond do
                is_integer(claims["iatu"]) -> claims["iatu"]
                is_integer(claims["iat"]) -> claims["iat"] * 1_000_000
                true -> nil
              end

            is_nil(issued_us) or cutoff_us > issued_us
        end
      else
        false
      end

    jti_revoked? or sub_revoked?
  end

  defp resolve_revocation_store(secret) do
    case State.get_global(@ns, :revocation_store) do
      nil ->
        sec = secret || State.get_global(@ns, :secret) || Env.raw("APP_KEY") || "default"
        sub = :crypto.hash(:sha256, sec) |> Base.encode16(case: :lower) |> binary_part(0, 16)
        dir = Path.join([System.tmp_dir!(), "lyn-token-revocations", sub])
        FileTokenRevocations.new(dir)

      store ->
        store
    end
  end

  defp store_revocation(%FileTokenRevocations{} = s, k, v, until_ts), do: FileTokenRevocations.put(s, k, v, until_ts)
  defp store_revocation(:memory, k, v, until_ts), do: :ets.insert(State.revocations_table(), {k, v, until_ts})
  defp store_revocation(mod, k, v, until_ts) when is_atom(mod), do: mod.put(k, v, until_ts)

  defp get_revocation(%FileTokenRevocations{} = s, k), do: FileTokenRevocations.get(s, k)
  defp get_revocation(:memory, k) do
    now = System.system_time(:second)
    case :ets.lookup(State.revocations_table(), k) do
      [{^k, v, until_ts}] when until_ts >= now -> v
      [{^k, _, _}] -> :ets.delete(State.revocations_table(), k); nil
      [] -> nil
    end
  end
  defp get_revocation(mod, k) when is_atom(mod), do: mod.get(k)

  # --- Impersonation (Studio Dev Tool)

  @doc """
  Makes `target_user` the one who is signed in, and remembers who it was before. An app that decides itself who is signed
  in (`current_user_resolver`) says how: `configure(impersonate_handler: fn user -> ... end)`, and
  `stop_impersonating_handler: fn -> ... end` for the way back.
  """
  def impersonate(target_user) when is_map(target_user) do
    if not impersonating?() do
      Session.put("_lyn_impersonator_id", id())
      Session.put("_lyn_impersonating", true)
    end

    case State.get_global(@ns, :impersonate_handler) do
      handler when is_function(handler, 1) ->
        handler.(target_user)
        clear_cache()

      _ ->
        State.pdelete(:lyn_auth_propagated)
        login(target_user)
    end
  end

  def stop_impersonating do
    if impersonating?() do
      orig = Session.get("_lyn_impersonator_id")
      Session.forget("_lyn_impersonator_id")
      Session.forget("_lyn_impersonating")

      case State.get_global(@ns, :stop_impersonating_handler) do
        handler when is_function(handler, 0) ->
          handler.()
          clear_cache()

        _ ->
          State.pdelete(:lyn_auth_propagated)
          if orig != nil, do: login(find_account(orig) || %{id_column() => orig}), else: logout()
      end
    end

    :ok
  end

  def impersonating?, do: Session.get("_lyn_impersonating") === true
  def impersonator_id, do: Session.get("_lyn_impersonator_id")

  @doc "Whether `impersonate/1` can change who is signed in: not when the app decides that itself and gave no way to switch."
  def can_impersonate? do
    is_function(State.get_global(@ns, :impersonate_handler), 1) or State.get_global(@ns, :current_user_resolver) == nil
  end

  @doc """
  The account with this id, or without one with this email address, or nil. Ids are compared as texts, so an id that a page
  sends back finds only the account it came from ("7x" isn't 7).
  """
  def find_account(id, email \\ "") do
    own_table? = State.get_global(@ns, :impersonatable_accounts) == nil and table?()
    row = if own_table?, do: account_row(id, email)

    cond do
      row != nil ->
        account(row)

      found = Enum.find(impersonatable_accounts(if(own_table?, do: 200, else: 1_000_000)), &same_account?(&1, id, email)) ->
        found

      id != nil and is_function(State.get_global(@ns, :user_resolver), 1) ->
        case State.get_global(@ns, :user_resolver).(id) do
          user when is_map(user) -> account(user)
          _ -> nil
        end

      true ->
        nil
    end
  end

  defp same_account?(account, nil, email), do: email != "" and is_binary(account["email"]) and String.downcase(account["email"]) == String.downcase(email)
  defp same_account?(account, id, _email), do: to_string(account["id"]) == to_string(id)

  defp account_row(id, email) do
    {column, value} = if id != nil, do: {id_column(), id}, else: {"email", email}

    with false <- is_binary(value) and String.contains?(value, <<0>>),
         true <- Enum.any?(Lyn.Db.Schema.columns(table_name()), &(&1["name"] == column)),
         %{} = row <- Db.table(table_name()) |> Query.where(column, value) |> Query.first() do
      # (the database may take "1.0" for the id 1)
      if id == nil or to_string(row[id_column()]) == to_string(id), do: row
    else
      _ -> nil
    end
  end

  defp table?, do: Db.has_connection?() and Lyn.Db.Schema.has_table?(table_name())

  @doc """
  An account as Studio and the Admin Console show it: never with its password, and with the value of the configured id column
  as `"id"`, also when the table has another column of that name. Nil without either.
  """
  def account(user) do
    user = strip_password(user)
    id = id_of(user)
    if id != nil, do: Map.put(user, "id", id)
  end

  @doc "The accounts that Studio and the console's quick sign-in offer: the app's own list, or the first ones of the users table."
  def impersonatable_accounts(limit \\ 50) do
    case State.get_global(@ns, :impersonatable_accounts) do
      fun when is_function(fun, 1) -> fun.(limit) |> Enum.filter(&is_map/1) |> Stream.map(&account/1) |> Stream.reject(&is_nil/1) |> Enum.take(limit)
      _ -> if table?(), do: Db.table(table_name()) |> Query.limit(limit) |> Query.get() |> Enum.map(&account/1) |> Enum.reject(&is_nil/1), else: []
    end
  end

  def strip_password(user) when is_map(user) do
    pw_col = password_column()

    user
    |> Map.new(fn {k, v} -> {to_string(k), v} end)
    |> Map.drop([pw_col, "password", "password_hash", "passwd"])
  end

  defp resolve_secret!(override) do
    sec = override || State.get_global(@ns, :secret) || Env.raw("APP_KEY")
    Env.check_secret!(sec || "", "The token signing secret (APP_KEY)")
  end

  def reset do
    State.clear_global(@ns)
    State.pdelete(:lyn_auth_user)
    State.pdelete(:lyn_auth_user_loaded)
    State.pdelete(:lyn_auth_propagated)
    State.pdelete(:lyn_auth_stateless_jti)
    State.pdelete(:lyn_auth_stateless_cookie)
    :ok
  end
end
