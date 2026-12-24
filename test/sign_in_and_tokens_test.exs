defmodule Lyn.SignInAndTokensTest do
  @moduledoc "Passwords that are hashed again, access tokens and their end, sign-in with other sites, and the signatures between services."
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Lyn.{Auth, Db, Live}
  alias Lyn.Auth.{FileTokenRevocations, OAuth}
  alias Lyn.Config.Env
  alias Lyn.Db.Query
  alias Lyn.Service.ServiceAuth
  alias Lyn.Test.DevApp

  @secret String.duplicate("s3cret-", 8)

  setup do
    DevApp.reset()
    Env.set("APP_KEY", @secret)
    on_exit(&DevApp.reset/0)
  end

  defp folder do
    dir = Path.join(System.tmp_dir!(), "lyn_tokens_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  describe "passwords" do
    setup do
      Db.connect("sqlite::memory:")
      Db.statement("CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT, password TEXT)")
      Auth.configure(pbkdf2_iterations: 100_000)
      Db.table("users") |> Query.insert(%{"email" => "ada@example.com", "password" => Auth.hash("right")})
      :ok
    end

    defp stored, do: Db.table("users") |> Query.where("id", 1) |> Query.first() |> Map.fetch!("password")

    test "one that was hashed with less work is hashed again when its owner signs in, and only then" do
      before = stored()
      refute Auth.needs_rehash?(before)
      Auth.configure(pbkdf2_iterations: 110_000)
      assert Auth.needs_rehash?(before)

      refute Auth.attempt(%{email: "ada@example.com", password: "wrong"})
      assert stored() == before

      assert Auth.attempt(%{email: "ada@example.com", password: "right"})
      assert stored() =~ "$lyn-pbkdf2-sha256$110000$"
      assert Auth.verify("right", stored())
      assert Auth.user()["email"] == "ada@example.com"
      refute Map.has_key?(Auth.user(), "password")
    end

    test "nobody gets in without a password, without saying who they are, or by a hash of another kind" do
      refute Auth.attempt(%{email: "ada@example.com"})
      refute Auth.attempt(%{email: "ada@example.com", password: ""})
      refute Auth.attempt(%{email: "ada@example.com", password: 12})
      refute Auth.attempt(%{password: "right"})
      refute Auth.attempt(%{email: "nobody@example.com", password: "right"})
      refute Auth.verify("right", "$2b$12$abcdefghijklmnopqrstuv")
      refute Auth.verify("right", nil)
      assert Auth.needs_rehash?("$2b$12$abcdefghijklmnopqrstuv")
      assert Auth.needs_rehash?("$lyn-pbkdf2-sha256$many$a$b")
      assert Auth.needs_rehash?(nil)
      assert Auth.guest?()
    end
  end

  describe "tokens" do
    test "one is good for its type, its audience and its time, and for nothing else" do
      token = Auth.issue_token(%{sub: 7}, type: "access", audience: "shop", ttl: 60)
      assert %{"sub" => 7, "aud" => "shop", "typ" => "access"} = Auth.verify_token(token, type: "access", audience: "shop")
      assert Auth.verify_token(token, type: "access") == nil
      assert Auth.verify_token(token, type: "access", audience: "bank") == nil
      assert Auth.verify_token(token, audience: "shop") == nil
      assert Auth.verify_token(token, type: "access", audience: "shop", secret: String.duplicate("other-", 8)) == nil
      assert Auth.verify_token("no token") == nil
      assert Auth.verify_token(nil) == nil

      now = System.system_time(:second)
      assert Auth.verify_token(Auth.issue_token(%{"iat" => now - 7200}, ttl: 3600)) == nil
      assert Auth.verify_token(Auth.issue_token(%{"iat" => now + 600})) == nil
      assert Auth.verify_token(Auth.issue_token(%{"nbf" => now + 600})) == nil
      assert %{"iatu" => iatu} = Auth.verify_token(Auth.issue_token(%{"iat" => now - 10}))
      assert iatu == (now - 10) * 1_000_000
    end

    for {name, store} <- [{"memory", quote(do: :memory)}, {"files", quote(do: FileTokenRevocations.new(folder()))}] do
      test "ending one token, or all of one person, with the list in #{name}" do
        Auth.use_revocation_store(unquote(store))
        now = System.system_time(:second)
        [mine, also_mine, hers] = for sub <- [7, 7, 8], do: Auth.issue_token(%{"sub" => sub})

        claims = Auth.verify_token(mine)
        Auth.revoke_token(claims["jti"], claims["exp"])
        assert Auth.verify_token(mine) == nil
        assert Auth.verify_token(mine, check_revoked: false)["sub"] == 7
        assert Auth.verify_token(also_mine)

        Auth.revoke_user_tokens(7)
        assert Auth.verify_token(also_mine) == nil
        assert Auth.verify_token(hers)
        # A token that was made before, without the time in microseconds
        assert Auth.verify_token(Auth.issue_token(%{"sub" => 7, "iat" => now - 5})) == nil
        # ...and the one of the next sign-in
        assert Auth.verify_token(Auth.issue_token(%{"sub" => 7, "iatu" => System.system_time(:microsecond) + 1}))
      end
    end

    test "a token that was taken back is refused, too, when its file can't be read" do
      dir = folder()
      store = FileTokenRevocations.new(dir)
      Auth.use_revocation_store(store)
      [one, all] = for sub <- [7, 8], do: Auth.issue_token(%{"sub" => sub})
      claims = Auth.verify_token(one)
      Auth.revoke_token(claims["jti"], claims["exp"])
      Auth.revoke_user_tokens(8)
      files = for f <- File.ls!(dir), do: Path.join(dir, f)
      refused = fn -> {Auth.verify_token(one), Auth.verify_token(all)} end

      log =
        capture_log(fn ->
          for damage <- ["", "{", "[]", ~s({"v": "x", "until": 9999999999}), ~s({"v": 1})] do
            for f <- files, do: File.write!(f, damage)
            assert refused.() == {nil, nil}
            FileTokenRevocations.prune(store)
          end

          # (whoever runs as root can read everything)
          for f <- files, do: File.chmod!(f, 0o000)
          assert refused.() == {nil, nil}
        end)

      assert log =~ "can't be read"
      assert Auth.verify_token(Auth.issue_token(%{"sub" => 9})), "of whom nothing was taken back"
      # Taken back anew, the file is whole again
      Auth.revoke_user_tokens(8)
      assert Auth.verify_token(Auth.issue_token(%{"sub" => 8, "iatu" => System.system_time(:microsecond) + 1}))
    end

    test "the list in files forgets what has run out, and nobody else can read it" do
      dir = folder()
      store = FileTokenRevocations.new(dir)
      now = System.system_time(:second)
      FileTokenRevocations.put(store, "old", 1, now - 5)
      FileTokenRevocations.put(store, "older", 1, now - 50)
      FileTokenRevocations.put(store, "kept", 2, now + 50)
      File.write!(Path.join(dir, "other"), "not json")

      assert Bitwise.band(File.stat!(dir).mode, 0o777) == 0o700
      assert FileTokenRevocations.get(store, "old") == nil
      assert FileTokenRevocations.get(store, "kept") == 2
      FileTokenRevocations.prune(store)
      assert length(File.ls!(dir)) == 2
      File.rm_rf!(dir)
      assert FileTokenRevocations.prune(store) == :ok
    end
  end

  describe "signing in with another site" do
    # What the site answers, by the end of the address
    defp site(answers) do
      me = self()

      OAuth.set_http_sender(fn req ->
        send(me, {:asked, req})
        path = URI.parse(req.url).path

        case Enum.find(answers, fn {ending, _} -> String.ends_with?(path, ending) end) do
          {_, {:error, _} = error} -> error
          {_, {status, body}} -> {:ok, %{status: status, headers: %{}, body: body}}
          {_, answer} -> {:ok, %{status: 200, headers: %{}, body: JSON.encode!(answer)}}
        end
      end)
    end

    defp sign_in(provider) do
      OAuth.configure(provider, %{client_id: "id", client_secret: "secret", redirect_uri: "https://app.example.com/back"})
      started = OAuth.authorization(provider)
      OAuth.handle_callback(provider, %{"code" => "c", "state" => started.state}, %{OAuth.state_cookie() => started.cookie})
    end

    test "only an email address that the site says is checked counts as one" do
      token = {"/token", %{"access_token" => "t", "refresh_token" => "r"}}

      site([token, {"/userinfo", %{"sub" => "g1", "name" => "Ada", "email" => "a@example.com", "email_verified" => true, "picture" => "p.png"}}])
      assert %{id: "g1", name: "Ada", email: "a@example.com", unverified_email: nil, avatar: "p.png", access_token: "t", refresh_token: "r"} = sign_in("google")
      site([token, {"/userinfo", %{"sub" => "g1", "email" => "a@example.com", "email_verified" => false}}])
      assert %{email: nil, unverified_email: "a@example.com"} = sign_in("google")

      site([token, {"/@me", %{"id" => "9", "username" => "ada", "email" => "a@example.com", "verified" => true, "avatar" => "abc"}}])
      assert %{email: "a@example.com", name: "ada", avatar: "https://cdn.discordapp.com/avatars/9/abc.png"} = sign_in("discord")
      site([token, {"/@me", %{"id" => "9", "email" => "a@example.com", "avatar" => nil}}])
      assert %{email: nil, unverified_email: "a@example.com", avatar: nil} = sign_in("discord")

      # (the company of the account decides what stands there)
      site([token, {"/me", %{"id" => "m", "displayName" => "Ada L", "userPrincipalName" => "ada@corp.example"}}])
      assert %{email: nil, unverified_email: "ada@corp.example", name: "Ada L"} = sign_in("microsoft")
    end

    test "GitHub is asked for the addresses, and the main one comes first" do
      token = {"/access_token", %{"access_token" => "t"}}
      user = {"/user", %{"id" => 5, "login" => "ada", "email" => "shown@example.com", "avatar_url" => "a.png"}}

      for {emails, expected} <- [
            {[%{"email" => "b@example.com", "verified" => true}, %{"email" => "a@example.com", "verified" => true, "primary" => true}], {"a@example.com", nil}},
            {[%{"email" => "a@example.com", "primary" => true}, %{"email" => "b@example.com", "verified" => true}], {"b@example.com", nil}},
            {[%{"email" => "a@example.com", "primary" => true, "verified" => false}], {nil, "shown@example.com"}},
            {%{"message" => "no list"}, {nil, "shown@example.com"}},
            {{403, "{}"}, {nil, "shown@example.com"}}
          ] do
        site([{"/user/emails", emails}, token, user])
        found = sign_in("github")
        assert {found.email, found.unverified_email} == expected
        assert found.id == "5" and found.avatar == "a.png"
      end

      assert_received {:asked, %{url: "https://github.com/login/oauth/access_token", body: body}}
      assert %{"code" => "c", "client_secret" => "secret", "code_verifier" => verifier} = URI.decode_query(body)
      assert byte_size(verifier) == 43
    end

    test "a provider of your own says whether its addresses are checked" do
      own = %{authorize_url: "https://id.example.com/auth", token_url: "https://id.example.com/token", user_url: "https://id.example.com/user"}
      answers = [{"/token", %{"access_token" => "t"}}, {"/user", %{"id" => 1.5, "email" => "a@example.com"}}]
      OAuth.register_provider("Own", own)
      site(answers)
      assert %{id: "1.5", email: nil, unverified_email: "a@example.com"} = sign_in("own")
      OAuth.register_provider("own", Map.put(own, :email_verified, true))
      assert %{email: "a@example.com"} = sign_in("own")
    end

    test "each thing that goes wrong is said, without what is secret" do
      ok = {"/token", %{"access_token" => "t"}}

      for {answers, message} <- [
            {[{"/token", {500, "secret inside"}}], "OAuth token exchange failed with HTTP 500"},
            {[{"/token", {200, "no json"}}], "OAuth token exchange returned invalid JSON"},
            {[{"/token", {:error, :timeout}}], "OAuth token exchange network error: :timeout"},
            {[{"/token", %{}}], "OAuth response missing access_token"},
            {[ok, {"/userinfo", {401, ""}}], "OAuth userinfo failed with HTTP 401"}
          ] do
        site(answers)
        assert_raise RuntimeError, message, fn -> sign_in("google") end
      end

      OAuth.configure("google", %{client_id: "id", client_secret: "secret", redirect_uri: "http://localhost/back"})
      %{state: state, cookie: cookie} = OAuth.authorization("google")
      name = OAuth.state_cookie()

      for {query, cookies, message} <- [
            {%{"error" => "access_denied"}, %{}, "OAuth provider returned error: access_denied"},
            {%{"state" => state}, %{name => cookie}, "Missing OAuth authorization code"},
            {%{"code" => "c"}, %{name => cookie}, "Missing OAuth state parameter"},
            {%{"code" => "c", "state" => state}, %{}, "Missing OAuth state cookie"},
            {%{"code" => "c", "state" => "else"}, %{name => cookie}, "OAuth state mismatch"},
            {%{"code" => "c", "state" => state}, %{name => cookie <> "x"}, "Invalid or expired OAuth state cookie"}
          ] do
        assert_raise RuntimeError, message, fn -> OAuth.handle_callback("google", query, cookies) end
      end

      # A cookie of one site isn't good for another
      OAuth.configure("discord", %{client_id: "id", client_secret: "secret", redirect_uri: "http://localhost/back"})
      assert_raise RuntimeError, ~r/state cookie/, fn -> OAuth.handle_callback("discord", %{"code" => "c", "state" => state}, %{name => cookie}) end
      assert_raise RuntimeError, "OAuth provider 'github' is not configured", fn -> OAuth.authorization("github") end
      OAuth.configure("unknown", %{})
      assert_raise RuntimeError, "Unknown OAuth provider 'unknown'", fn -> OAuth.authorization("unknown") end
    end

    test "the redirect sends its cookie over HTTPS only where the way back is HTTPS, and it can be removed the same way" do
      for {back, secure?} <- [{"https://app.example.com/back", true}, {"http://localhost/back", false}] do
        OAuth.configure("google", %{client_id: "id", client_secret: "secret", redirect_uri: back})
        response = OAuth.redirect("google", pkce: false, scopes: ["openid"])
        assert response.status == 302
        query = response.headers["Location"] |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
        assert query["scope"] == "openid" and query["redirect_uri"] == back
        refute Map.has_key?(query, "code_challenge")
        assert response.headers["Set-Cookie"] =~ "HttpOnly"
        assert response.headers["Set-Cookie"] =~ "Secure" == secure?
        assert OAuth.clear_state_cookie("google") =~ "Max-Age=0"
        assert OAuth.clear_state_cookie("google") =~ "Secure" == secure?
      end

      refute OAuth.clear_state_cookie() =~ "Secure"
      refute OAuth.clear_state_cookie("never configured") =~ "Secure"
    end

    test "without APP_KEY the state is signed with what only the app and the site know" do
      Env.reset()
      OAuth.configure("google", %{client_id: "id", client_secret: "secret", redirect_uri: "http://localhost/back"})
      %{cookie: cookie} = OAuth.authorization("google")
      assert OAuth.verify_state!(cookie, "google", %{client_secret: "secret"})["p"] == "google"
      assert_raise RuntimeError, ~r/state cookie/, fn -> OAuth.verify_state!(cookie, "google", %{client_secret: "other"}) end
      OAuth.configure("google", %{client_id: "id", redirect_uri: "http://localhost/back"})
      assert_raise RuntimeError, ~r/APP_KEY is required/, fn -> OAuth.authorization("google") end
    end
  end

  describe "services" do
    test "a signature with a key pair is good for one caller, one request, once" do
      mine = ServiceAuth.generate_keypair()
      hers = ServiceAuth.generate_keypair()
      ServiceAuth.use_keys(mine.private_key, %{"shop" => mine.public_key, "bank" => [hers.public_key]})

      issue = fn opts -> ServiceAuth.issue("billing", "body", Keyword.merge([caller: "shop"], opts)) end
      token = issue.(user: %{"id" => 7, "password" => "x"}, ip: "203.0.113.9", console: true)

      assert {:ok, claims} = ServiceAuth.verify_token(token, "body", audience: "billing")
      assert %{"svc" => "shop", "sub" => 7, "user" => %{"id" => 7} = user, "ip" => "203.0.113.9", "console" => true} = claims
      refute Map.has_key?(user, "password")
      assert {:error, 401, "Service token replay detected"} = ServiceAuth.verify_token(token, "body", audience: "billing")
      assert {:error, 401, _} = ServiceAuth.verify_token(issue.([]), "other body", audience: "billing")
      assert {:error, 401, _} = ServiceAuth.verify_token(issue.([]), "body", audience: "stock")
      assert {:error, 401, "Invalid Ed25519 service signature"} = ServiceAuth.verify_token(issue.(caller: "bank"), "body", audience: "billing")
      assert {:error, 401, _} = ServiceAuth.verify_token(issue.(caller: "nobody"), "body", audience: "billing")
      assert {:error, 403, "Caller service 'shop' is not permitted"} = ServiceAuth.verify_token(issue.([]), "body", audience: "billing", allowed_services: ["bank"])
      assert {:error, 401, _} = ServiceAuth.verify_token("ed25519.x.y", "body", audience: "billing")
      # A shared key is no way around the key pairs
      assert {:error, 401, "Ed25519 service token required"} = ServiceAuth.verify_token("a.b", "body", audience: "billing")
    end

    test "the keys of the callers can stand in the environment" do
      %{public_key: public, private_key: private} = ServiceAuth.generate_keypair()
      refute ServiceAuth.signs?()
      Env.set("LYN_SERVICE_SIGNING_KEY", private)
      Env.set("LYN_SERVICE_PUBLIC_KEYS", "nonsense, shop : #{public}")
      assert ServiceAuth.signs?()
      token = ServiceAuth.issue("billing", "", caller: "shop")
      assert {:ok, %{"svc" => "shop"}} = ServiceAuth.verify_token(token, "", audience: "billing")
    end

    test "a list of used tokens of your own is asked, and it can be left out" do
      Env.set("INTERNAL_SERVICE_KEY", @secret)
      me = self()
      ServiceAuth.prevent_replay(fn jti, exp -> send(me, {:used, jti, exp}) && false end)
      token = ServiceAuth.issue("billing", "", caller: "shop")
      assert {:error, 401, "Service token replay detected"} = ServiceAuth.verify_token(token, "", audience: "billing")
      assert_received {:used, _, exp} when is_integer(exp)
      ServiceAuth.allow_replay()
      for _ <- 1..2, do: assert({:ok, _} = ServiceAuth.verify_token(token, "", audience: "billing"))

      Env.set("INTERNAL_SERVICE_KEY", "too short")
      assert {:error, 401, _} = ServiceAuth.verify_token(token, "", audience: "billing")
    end
  end

  describe "who hears a channel" do
    test "the guard gets the user and what stands in the name, and only true lets in" do
      me = self()
      Live.channel("open", fn -> true end, watch: false)
      Live.channel("staff", fn user -> user["staff"] end, watch: false)
      Live.channel("room:{house}/{room}", fn user, house, room -> send(me, {house, room}) && user["id"] == 1 end, watch: false)

      assert Live.can_subscribe?("open", nil)
      assert Live.can_subscribe?("staff", %{"staff" => true})
      refute Live.can_subscribe?("staff", %{"staff" => "yes"})
      assert Live.can_subscribe?("room:a/b", %{"id" => 1})
      assert_received {"a", "b"}
      refute Live.can_subscribe?("room:a/b", %{"id" => 2})
      refute Live.can_subscribe?("room:a", %{"id" => 1})
      refute Live.can_subscribe?("open\n", nil)
      refute Live.can_subscribe?("", nil)
      refute Live.can_subscribe?(nil, nil)
    end

    test "a hub gets a signed list of channels, for a time" do
      assert Live.hub_connection_for(["a"]) == nil
      assert_raise RuntimeError, ~r/not configured/, fn -> Live.sign_token(["a"]) end
      Live.use_hub("https://hub.example.com")
      assert Live.hub_connection_for(["a"]) == %{"hub" => "https://hub.example.com"}
      assert_raise RuntimeError, ~r/secret is required/, fn -> Live.sign_token(["a"]) end
      Live.use_hub("https://hub.example.com", "hub secret")
      assert %{"hub" => "https://hub.example.com", "token" => token} = Live.hub_connection_for(["a", "b"], 60)
      now = System.system_time(:second)
      assert Live.verify_token(token) == ["a", "b"]
      assert Live.verify_token(token, now + 120) == nil
      assert Live.verify_token(token <> "x") == nil
      Live.use_hub("https://hub.example.com", "another secret")
      assert Live.verify_token(token) == nil
    end

    test "a function says which channels hear of a write" do
      Db.connect("sqlite::memory:")
      Db.statement("CREATE TABLE orders (id INTEGER PRIMARY KEY, shop TEXT)")
      Live.watch("orders", fn "orders", action, _ -> if action == "insert", do: ["shop:a", "shop:b"] end)
      Live.watch("orders", fn _, action, _ -> if action == "delete", do: :gone end)
      Db.table("orders") |> Query.insert(%{"shop" => "a"})
      Db.table("orders") |> Query.where("id", 1) |> Query.update(%{"shop" => "b"})
      Db.table("orders") |> Query.where("id", 1) |> Query.delete()

      channels = Live.since(["shop:a", "shop:b", "gone", "orders"], 0) |> Map.fetch!("events") |> Enum.map(&{&1["channel"], &1["event"]})
      assert channels == [{"shop:a", "insert"}, {"shop:b", "insert"}, {"gone", "delete"}]
      assert Live.prune(0, nil, System.system_time(:second) + 10) == 3
      Db.disconnect()
      assert Live.prune(0) == 0
    end
  end
end
