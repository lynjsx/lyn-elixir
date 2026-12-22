defmodule Lyn.Admin.SignIn do
  @moduledoc """
  Signing in to the Admin Console, and what a session there rests on.

  A session remembers how it was made, and a mark of the password it was made with. It is over as soon as that no longer
  holds: another password or role, an account that is gone, another way to sign in, or for the developer's quick sign-in a
  visit from elsewhere or under another name. One without a mark, made before there were marks, is over too.
  """

  alias Lyn.{Auth, Db}
  alias Lyn.Admin.{Access, AdminPanel}
  alias Lyn.Auth.{RateLimiter, Session}
  alias Lyn.Db.{Query, Schema}
  alias Lyn.Http.{JsonBody, Request}

  @key "_lyn_admin_auth"
  @account_attempts 20
  @account_window 300
  # An address that has signed in to an account isn't kept out by what others try on it
  @known_seconds 30 * 86_400

  @doc "Who is signed in to the console, as the account is now: `%{user: user, trusted: trusted}` or nil. A session that is over is removed."
  def current(%AdminPanel{} = panel, %Request{} = req) do
    case Session.get(@key) do
      nil ->
        nil

      session ->
        found = recheck(session, panel, req)
        if found == nil, do: forget(session)
        found
    end
  end

  defp recheck(%{"kind" => "env", "mark" => mark, "user" => user}, panel, _req) when is_binary(mark) do
    with :env <- Access.backend(panel), [salt, _] <- String.split(mark, ":"), true <- same?(mark, env_mark(salt)), do: %{user: user, trusted: true}, else: (_ -> nil)
  end

  defp recheck(%{"kind" => "authenticate", "user" => user} = session, panel, _req) do
    if Access.backend(panel) == :authenticate, do: %{user: user, trusted: session["trusted"] === true}
  end

  defp recheck(%{"kind" => "users", "id" => id, "mark" => mark}, panel, _req) when is_binary(mark) do
    if Access.backend(panel) == :users, do: account(id, mark, panel, false)
  end

  defp recheck(%{"kind" => "quick", "id" => id, "mark" => "quick:" <> mark}, panel, req) do
    if Access.quick_sign_in?(panel, req), do: account(id, mark, panel, true)
  end

  defp recheck(_session, _panel, _req), do: nil

  defp account(id, mark, panel, quick?) do
    with row when row != nil <- find(id),
         true <- same?(mark, password_mark(row)),
         true <- not (quick? or Access.needs_administrator?(panel)) or Access.administrator?(row) do
      %{user: Auth.strip_password(row), trusted: quick?}
    else
      _ -> nil
    end
  end

  # The quick sign-in signed the developer in to the app as well, which ends with it
  defp forget(session) do
    Session.forget(@key)

    if is_map(session) and session["kind"] == "quick" and Session.get("_lyn_auth_id") == session["id"] do
      Session.forget("_lyn_auth_id")
      Auth.clear_cache()
    end
  end

  # An account of the users table, or of the app's own list of accounts
  defp find(id) do
    if Access.users_table?(), do: Db.table(Auth.table_name()) |> Query.find(id, Auth.id_column()), else: Auth.find_account(id)
  end

  defp password_mark(row), do: :crypto.hash(:sha256, ["lyn-admin|", to_string(row[Auth.password_column()] || "")]) |> Base.encode16(case: :lower) |> binary_part(0, 32)

  # The password is in the clear in LYN_ADMIN_PASSWORD, and sessions may be on disk: guessing it from the mark takes work
  defp env_mark(salt) do
    secret = "#{env_user()}|#{Access.env("LYN_ADMIN_PASSWORD_HASH") || Access.env("LYN_ADMIN_PASSWORD")}"
    salt <> ":" <> (:crypto.pbkdf2_hmac(:sha256, secret, salt, 20_000, 32) |> Base.encode16(case: :lower))
  end

  defp env_user, do: Access.env("LYN_ADMIN_EMAIL") || Access.env("LYN_ADMIN_USER") || "admin"

  defp same?(a, b), do: byte_size(a) == byte_size(b) and :crypto.hash_equals(a, b)

  # --- Signing in -------------------------------------------------------------------------------------------------------

  @doc "`{:ok, user}`, or `{:error, status, message}`, or `{:error, 429, message, seconds}`."
  def login(%AdminPanel{} = panel, %Request{} = req) do
    address = RateLimiter.address_key(req.ip)

    with :ok <- attempt("lyn_admin_login:#{address}", 10, 60),
         body = JsonBody.of(req),
         field = Enum.find(["email", "username", "identity"], &JsonBody.has?(body, &1)) || "email",
         identity = body |> JsonBody.text(field) |> String.trim(),
         password = JsonBody.text(body, "password"),
         :ok <- if(identity == "" or password == "", do: {:error, 422, "Email/username and password are required."}, else: :ok),
         account = :crypto.hash(:sha256, String.downcase(identity)) |> Base.encode16(case: :lower),
         :ok <- account_attempt(account, address),
         {:ok, user, session} <- verify(Access.backend(panel), panel, identity, password, req),
         :ok <- allowed(panel, user, session) do
      start(user, session)
      # (the address's count stays: signing in to an account of your own must not buy more guesses at another)
      RateLimiter.clear("lyn_admin_login_account:#{account}")
      RateLimiter.hit("lyn_admin_login_known:#{account}:#{address}", @known_seconds)
      {:ok, shown(user)}
    end
  end

  defp attempt(bucket, limit, seconds) do
    case RateLimiter.attempt(bucket, limit, seconds) do
      {:ok, _} -> :ok
      {:error, wait} -> {:error, 429, "Too many login attempts. Try again in #{wait}s.", wait}
    end
  end

  defp account_attempt(account, address) do
    if RateLimiter.too_many_attempts?("lyn_admin_login_known:#{account}:#{address}", 1), do: :ok, else: attempt("lyn_admin_login_account:#{account}", @account_attempts, @account_window)
  end

  @wrong {:error, 401, "Invalid email/username or password."}

  defp verify(:authenticate, panel, identity, password, req) do
    result = if is_function(panel.authenticate, 3), do: panel.authenticate.(identity, password, req), else: panel.authenticate.(identity, password)

    case result do
      true ->
        {:ok, %{"email" => identity, "name" => identity, "role" => "admin"}, %{"kind" => "authenticate", "trusted" => true}}

      %{} = user ->
        user = Auth.strip_password(user)
        if user[Auth.id_column()] != nil, do: Auth.login(user)
        {:ok, user, %{"kind" => "authenticate"}}

      _ ->
        @wrong
    end
  end

  defp verify(:env, _panel, identity, password, _req) do
    hash = Access.env("LYN_ADMIN_PASSWORD_HASH")
    right? = if hash, do: Auth.verify(password, hash), else: same?(password, Access.env("LYN_ADMIN_PASSWORD"))

    if same?(String.downcase(identity), String.downcase(env_user())) and right?,
      do: {:ok, %{"email" => env_user(), "name" => "Admin", "role" => "admin"}, %{"kind" => "env", "mark" => env_mark(Base.encode16(:crypto.strong_rand_bytes(8)))}},
      else: @wrong
  end

  defp verify(:users, _panel, identity, password, _req) do
    row = login_row(identity)

    if (row && Auth.attempt(%{Auth.id_column() => row[Auth.id_column()], Auth.password_column() => password})) || Auth.verify_nobody(password) do
      row = find(row[Auth.id_column()])
      {:ok, Auth.strip_password(row), %{"kind" => "users", "id" => row[Auth.id_column()], "mark" => password_mark(row)}}
    else
      @wrong
    end
  end

  defp verify(nil, _panel, _identity, _password, _req) do
    {:error, 400, "No authentication backend configured. Connect a database with a users table, set LYN_ADMIN_PASSWORD_HASH, or pass authenticate: to Lyn.Http.App.admin/2."}
  end

  defp login_row(identity) do
    if String.contains?(identity, <<0>>) or not String.valid?(identity) do
      nil
    else
      columns = Auth.table_name() |> Schema.columns() |> Enum.map(& &1["name"])
      tries = [{"email", String.downcase(identity)}, {"email", identity}, {"username", identity}]
      Enum.find_value(tries, fn {column, value} -> if column in columns, do: Db.table(Auth.table_name()) |> Query.where(column, value) |> Query.first() end)
    end
  end

  defp allowed(panel, user, session) do
    trusted? = session["kind"] == "env" or session["trusted"] === true

    refused =
      cond do
        trusted? ->
          nil

        panel.ability != nil ->
          if not Auth.user_can?(user, panel.ability), do: "Account does not have the required '#{panel.ability}' permission."

        Access.needs_administrator?(panel) and not Access.administrator?(user) ->
          "This account isn't an administrator's (a role of #{Enum.join(Access.roles(), ", ")}). To let others in, pass ability: to Lyn.Http.App.admin/2."

        true ->
          nil
      end

    if refused do
      Session.forget(@key)
      Auth.logout()
      {:error, 403, refused}
    else
      :ok
    end
  end

  defp start(user, session) do
    Session.regenerate()
    Session.put(@key, Map.put(session, "user", user))
  end

  def logout do
    Session.forget(@key)
    Auth.logout()
    :ok
  end

  # --- The developer's sign-in ------------------------------------------------------------------------------------------

  @doc "The administrators to pick from, without a password. Empty for anybody but the developer."
  def quick_accounts(%AdminPanel{} = panel, %Request{} = req) do
    if Access.quick_sign_in?(panel, req), do: Auth.impersonatable_accounts(1000) |> Enum.filter(&Access.admin_role?/1) |> Enum.take(50), else: []
  end

  def quick(%AdminPanel{} = panel, %Request{} = req) do
    if Access.quick_sign_in?(panel, req) do
      id = req |> JsonBody.of() |> JsonBody.id()
      account = id && Enum.find(quick_accounts(panel, req), &(to_string(&1["id"]) == to_string(id)))
      row = account && find(account["id"])

      cond do
        id == nil ->
          {:error, 422, "Specify an admin account id"}

        row == nil ->
          {:error, 403, "Admin account not found or does not have an admin role"}

        true ->
          Auth.login(account)
          start(account, %{"kind" => "quick", "id" => account["id"], "mark" => "quick:" <> password_mark(row)})
          {:ok, shown(account)}
      end
    else
      {:error, 403, "Quick admin picker is only available on localhost in development"}
    end
  end

  @doc "A user as the console's page gets it: nothing else of the row, which may hold secrets."
  def shown(nil), do: nil

  def shown(user) do
    %{
      "id" => user[Auth.id_column()] || user["id"],
      "name" => text(user["name"] || user["fullName"] || user["full_name"] || user["email"]),
      "email" => text(user["email"]),
      "role" => text(user["role"])
    }
  end

  defp text(nil), do: nil
  defp text(value) when is_binary(value) or is_atom(value) or is_number(value), do: to_string(value)
  defp text(value), do: inspect(value)
end
