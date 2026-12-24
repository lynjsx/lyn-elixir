defmodule Lyn.AuthOAuthRbacTest do
  use ExUnit.Case, async: false

  alias Lyn.Auth
  alias Lyn.Auth.{OAuth, RateLimiter, Session}
  alias Lyn.Config.Env
  alias Lyn.Db
  alias Lyn.Db.{Query, Schema, Table}
  alias Lyn.Http.Request
  alias Lyn.Permissions
  alias Lyn.State

  setup do
    State.reset_request_state()
    Env.reset()
    Db.disconnect()
    Auth.reset()
    Permissions.reset()
    RateLimiter.reset()
    Session.reset()
    OAuth.reset()

    Db.connect("sqlite::memory:")

    Schema.create("users", fn t ->
      t
      |> Table.id()
      |> Table.string("name")
      |> Table.string("email")
      |> Table.unique_col()
      |> Table.string("password")
      |> Table.string("role")
      |> Table.default("member")
    end)

    on_exit(fn ->
      State.reset_request_state()
      Env.reset()
      Db.disconnect()
      Auth.reset()
      Permissions.reset()
      RateLimiter.reset()
      Session.reset()
      OAuth.reset()
    end)

    :ok
  end

  describe "Password hashing, Auth login, Session & Tokens" do
    test "PBKDF2 600k hash/verify, bounded iterations, login/logout, CSRF, flash" do
      hash = Auth.hash("correct-horse-battery")
      assert String.starts_with?(hash, "$lyn-pbkdf2-sha256$600000$")
      assert Auth.verify("correct-horse-battery", hash)
      refute Auth.verify("wrong-password", hash)
      refute Auth.verify("x", "$lyn-pbkdf2-sha256$99999999$aaaa$bbbb")

      Db.table("users")
      |> Query.insert(%{
        "name" => "Ada",
        "email" => "ada@example.com",
        "password" => hash,
        "role" => "admin"
      })

      req = Request.new(method: "GET", path: "/")
      Session.load_from_request(req)
      old_sid = Session.id()
      csrf = Session.csrf_token()
      assert Session.verify_csrf(csrf)
      refute Session.verify_csrf("bad-token")

      assert Auth.attempt(%{"email" => "ada@example.com", "password" => "correct-horse-battery"}) === true
      user = Auth.user()
      refute Map.has_key?(user, "password")
      assert Auth.check?()
      assert Session.id() != old_sid

      Session.flash("notice", "Welcome!")
      assert Session.get_flash("notice") == "Welcome!"
      assert Session.get_flash("notice") == nil

      Auth.logout()
      refute Auth.check?()
    end

    test "stateless HMAC token issuance, audience/type binding, and revocation" do
      secret = String.duplicate("k", 40)
      Env.set("APP_KEY", secret)
      Auth.use_stateless_token(secret: secret)

      tok = Auth.issue_token(%{"id" => 7, "email" => "ada@example.com"}, ttl: 300, audience: "api")
      claims = Auth.verify_token(tok, audience: "api")
      assert is_map(claims)
      assert claims["id"] == 7
      assert is_nil(Auth.verify_token(tok, audience: "wrong-aud"))

      Auth.revoke_token(claims["jti"], claims["exp"])
      assert is_nil(Auth.verify_token(tok, audience: "api"))
    end
  end

  describe "RateLimiter" do
    test "enforces max attempts and Retry-After and supports clear" do
      assert {:ok, _} = RateLimiter.attempt("k1", 3, 60)
      assert {:ok, _} = RateLimiter.attempt("k1", 3, 60)
      assert {:ok, _} = RateLimiter.attempt("k1", 3, 60)
      assert {:error, retry} = RateLimiter.attempt("k1", 3, 60)
      assert retry > 0 and retry <= 60

      RateLimiter.clear("k1")
      assert {:ok, _} = RateLimiter.attempt("k1", 3, 60)
    end
  end

  describe "OAuth (PKCE S256 + state replay protection)" do
    test "builds PKCE authorize URL, rejects bad/replayed state, and enforces verified email" do
      secret = String.duplicate("s", 40)
      Env.set("APP_KEY", secret)
      OAuth.set_state_secret(secret)

      OAuth.configure("github", %{
        client_id: "cid",
        client_secret: "csec",
        redirect_uri: "https://app.test/auth/github/callback"
      })

      auth_info = OAuth.authorization("github", scopes: ["read:user", "user:email"])
      uri = URI.parse(auth_info.url)
      qs = URI.decode_query(uri.query)
      assert qs["code_challenge_method"] == "S256"
      assert is_binary(qs["state"]) and byte_size(qs["state"]) > 20

      OAuth.set_http_sender(fn req ->
        cond do
          String.contains?(req.url, "access_token") ->
            {:ok, %{status: 200, headers: %{}, body: JSON.encode!(%{"access_token" => "tok_123"})}}

          String.ends_with?(req.url, "/user/emails") ->
            {:ok, %{status: 200, headers: %{}, body: JSON.encode!([%{"email" => "ada@gh.test", "primary" => true, "verified" => true}])}}

          String.ends_with?(req.url, "/user") ->
            {:ok, %{status: 200, headers: %{}, body: JSON.encode!(%{"id" => 42, "login" => "ada", "name" => "Ada"})}}
        end
      end)

      cookies = %{OAuth.state_cookie() => auth_info.cookie}
      profile = OAuth.handle_callback("github", %{"code" => "abc", "state" => qs["state"]}, cookies)
      assert profile.email == "ada@gh.test"

      # H-07: Replay of the same state MUST be rejected
      assert_raise RuntimeError, fn ->
        OAuth.handle_callback("github", %{"code" => "abc", "state" => qs["state"]}, cookies)
      end
    end
  end

  describe "an OAuth profile" do
    setup do
      Env.set("APP_KEY", String.duplicate("s", 40))
      OAuth.set_state_secret(String.duplicate("s", 40))
      for provider <- ["github", "google"], do: OAuth.configure(provider, %{client_id: "cid", client_secret: "csec", redirect_uri: "https://app.test/back"})
      :ok
    end

    defp signed_in(provider, profile) do
      OAuth.set_http_sender(fn req ->
        body = if req.url =~ "token", do: %{"access_token" => "tok_123"}, else: if(req.url =~ "/emails", do: [], else: profile)
        {:ok, %{status: 200, headers: %{}, body: JSON.encode!(body)}}
      end)

      info = OAuth.authorization(provider)
      state = URI.decode_query(URI.parse(info.url).query)["state"]
      OAuth.handle_callback(provider, %{"code" => "abc", "state" => state}, %{OAuth.state_cookie() => info.cookie}).id
    end

    test "has the id that the provider gave" do
      assert signed_in("github", %{"id" => 42}) == "42"
      assert signed_in("github", %{"id" => 0}) == "0"
      assert signed_in("google", %{"sub" => "10769150350006150715113082367"}) == "10769150350006150715113082367"
    end

    test "without an id signs nobody in: all of them would be one user" do
      for provider <- ["github", "google"], id <- [nil, "", "  ", false, true, [], [1], %{}, %{"a" => 1}], key <- ["id", "sub"] do
        assert_raise RuntimeError, ~r/#{provider} sent has no id/, fn -> signed_in(provider, %{key => id, "name" => "Ada"}) end
      end

      assert_raise RuntimeError, ~r/has no id/, fn -> signed_in("github", %{"login" => "ada"}) end
    end
  end

  describe "Granular RBAC Permissions (7 SQL tables)" do
    test "creates roles, groups, permissions, checks wildcards & delegates via Auth.can?" do
      Permissions.ensure_tables()

      for tbl <- ~w(lyn_permission_objects lyn_roles lyn_role_permissions lyn_user_groups lyn_user_group_members lyn_group_roles lyn_user_roles) do
        assert Schema.has_table?(tbl), "Missing RBAC table #{tbl}"
      end

      Permissions.define("tasks.create", label: "Create Tasks", group: "Tasks")
      Permissions.define("tasks.delete", label: "Delete Tasks", group: "Tasks")

      uid =
        Db.table("users")
        |> Query.insert_get_id(%{
          "name" => "Editor",
          "email" => "ed@example.com",
          "password" => Auth.hash("pw"),
          "role" => "member"
        })
        |> String.to_integer()

      role = Permissions.create_role("Task Manager", slug: "task_mgr", permissions: ["tasks.*", "reports:read"])
      assert role["permissionCount"] == 2

      grp = Permissions.create_user_group("Engineering", slug: "eng", role_ids: [role["id"]], member_ids: [uid])
      assert grp["slug"] == "eng"

      user = %{"id" => uid, "email" => "ed@example.com", "role" => "member"}
      Auth.login(user)

      assert Permissions.allowed?("tasks.create")
      assert Permissions.allowed?("tasks.delete")
      assert Permissions.allowed?("reports:read")
      assert Permissions.allowed?("billing.refund|tasks.create")
      refute Permissions.allowed?("billing.refund")
      assert Auth.can?("tasks.create")
      refute Auth.can?("billing.refund")

      info = Permissions.inspect_user(uid)
      assert "tasks.*" in (info["effectivePermissions"] || info["permissions"] || [])
    end
  end
end
