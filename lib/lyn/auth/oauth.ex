defmodule Lyn.Auth.OAuthUser do
  @moduledoc "Normalized OAuth 2.0 user profile separating provider-verified `email` from `unverified_email` (H-20)."

  defstruct provider: nil,
            id: nil,
            name: nil,
            email: nil,
            unverified_email: nil,
            avatar: nil,
            access_token: nil,
            refresh_token: nil,
            raw: %{}
end

defmodule Lyn.Auth.OAuth do
  @moduledoc """
  Zero-dependency OAuth 2.0 Authorization Code + PKCE (`S256`) client for GitHub, Google,
  Discord, Microsoft, and custom OIDC providers (H-17, H-20, H-31).
  """

  alias Lyn.Auth.{OAuthUser, Session}
  alias Lyn.Config.Env
  alias Lyn.Http.Outbound
  alias Lyn.State

  @ns :oauth
  @state_cookie "_lyn_oauth_state"
  @state_type "lyn-oauth-state"
  @state_ttl 600

  @builtin_providers %{
    "github" => %{
      authorize_url: "https://github.com/login/oauth/authorize",
      token_url: "https://github.com/login/oauth/access_token",
      user_url: "https://api.github.com/user",
      emails_url: "https://api.github.com/user/emails",
      default_scopes: ["read:user", "user:email"],
      extra_authorize_params: %{}
    },
    "google" => %{
      authorize_url: "https://accounts.google.com/o/oauth2/v2/auth",
      token_url: "https://oauth2.googleapis.com/token",
      user_url: "https://openidconnect.googleapis.com/v1/userinfo",
      default_scopes: ["openid", "email", "profile"],
      extra_authorize_params: %{"access_type" => "offline", "prompt" => "select_account"}
    },
    "discord" => %{
      authorize_url: "https://discord.com/api/oauth2/authorize",
      token_url: "https://discord.com/api/oauth2/token",
      user_url: "https://discord.com/api/users/@me",
      default_scopes: ["identify", "email"],
      extra_authorize_params: %{}
    },
    "microsoft" => %{
      authorize_url: "https://login.microsoftonline.com/common/oauth2/v2.0/authorize",
      token_url: "https://login.microsoftonline.com/common/oauth2/v2.0/token",
      user_url: "https://graph.microsoft.com/v1.0/me",
      default_scopes: ["openid", "profile", "email", "User.Read"],
      extra_authorize_params: %{}
    }
  }

  def state_cookie, do: @state_cookie
  def state_type, do: @state_type

  def configure(provider, config) when is_map(config) do
    p = provider |> to_string() |> String.downcase()
    State.put_global(@ns, {:cfg, p}, config)
    :ok
  end

  def register_provider(name, def_map) when is_map(def_map) do
    p = name |> to_string() |> String.downcase()
    State.put_global(@ns, {:provider, p}, def_map)
    :ok
  end

  def set_state_secret(secret), do: State.put_global(@ns, :state_secret, secret)
  def set_http_sender(sender), do: State.put_global(@ns, :http_sender, sender)

  def reset do
    State.clear_global(@ns)
    :ok
  end

  def authorization(provider, opts \\ []) do
    p = provider |> to_string() |> String.downcase()
    cfg = get_config!(p)
    pdef = get_provider_def!(p)
    pkce = Keyword.get(opts, :pkce, Map.get(cfg, :pkce, true))
    scopes = Keyword.get(opts, :scopes, Map.get(cfg, :scopes, Map.get(pdef, :default_scopes, [])))

    state_val = :crypto.strong_rand_bytes(24) |> Base.url_encode64(padding: false)
    verifier = if pkce, do: :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false), else: nil

    params =
      %{
        "client_id" => cfg[:client_id] || cfg["client_id"],
        "redirect_uri" => cfg[:redirect_uri] || cfg["redirect_uri"],
        "response_type" => "code",
        "scope" => Enum.join(scopes, " "),
        "state" => state_val
      }
      |> Map.merge(Map.get(pdef, :extra_authorize_params, %{}))

    params =
      if pkce and verifier do
        challenge = :crypto.hash(:sha256, verifier) |> Base.url_encode64(padding: false)
        params |> Map.put("code_challenge", challenge) |> Map.put("code_challenge_method", "S256")
      else
        params
      end

    cookie_payload = %{
      "typ" => @state_type,
      "p" => p,
      "s" => state_val,
      "v" => verifier,
      "exp" => System.system_time(:second) + @state_ttl
    }

    cookie_val = sign_state(cookie_payload, cfg)
    url = "#{pdef[:authorize_url] || pdef["authorizeUrl"]}?#{URI.encode_query(params)}"

    %{url: url, state: state_val, verifier: verifier, cookie: cookie_val}
  end

  def redirect(provider, opts \\ []) do
    p = provider |> to_string() |> String.downcase()
    cfg = get_config!(p)
    auth = authorization(p, opts)
    redirect_uri = to_string(cfg[:redirect_uri] || cfg["redirect_uri"] || "")
    secure = Keyword.get(opts, :secure_cookie, String.starts_with?(redirect_uri, "https://"))

    cookie_hdr =
      Session.format_cookie(@state_cookie, auth.cookie,
        http_only: true,
        same_site: "Lax",
        max_age: @state_ttl,
        secure: secure
      )

    %Lyn.Http.Response{
      status: 302,
      headers: %{
        "Location" => auth.url,
        "Cache-Control" => "no-store",
        "Set-Cookie" => cookie_hdr
      },
      body: ""
    }
  end

  def clear_state_cookie(provider \\ nil) do
    secure =
      case provider do
        nil ->
          Env.is_production?()

        p ->
          case State.get_global(@ns, {:cfg, String.downcase(to_string(p))}) do
            cfg when is_map(cfg) -> String.starts_with?(to_string(cfg[:redirect_uri] || cfg["redirect_uri"] || ""), "https://")
            _ -> Env.is_production?()
          end
      end

    Session.format_cookie(@state_cookie, "", http_only: true, same_site: "Lax", max_age: 0, secure: secure)
  end

  def handle_callback(provider, query, cookies, opts \\ []) when is_map(query) and is_map(cookies) do
    p = provider |> to_string() |> String.downcase()
    cfg = get_config!(p)
    pdef = get_provider_def!(p)
    sender = Keyword.get(opts, :sender, State.get_global(@ns, :http_sender))

    q = Map.new(query, fn {k, v} -> {to_string(k), v} end)
    c = Map.new(cookies, fn {k, v} -> {to_string(k), v} end)

    if err = q["error"] do
      raise RuntimeError, "OAuth provider returned error: #{err}"
    end

    code = q["code"]
    state = q["state"]
    if not is_binary(code) or code == "", do: raise(RuntimeError, "Missing OAuth authorization code")
    if not is_binary(state) or state == "", do: raise(RuntimeError, "Missing OAuth state parameter")

    raw_cookie = c[@state_cookie]
    if not is_binary(raw_cookie) or raw_cookie == "", do: raise(RuntimeError, "Missing OAuth state cookie")

    parsed = verify_state!(raw_cookie, p, cfg)

    expected_state = parsed["s"]

    if not is_binary(expected_state) or byte_size(expected_state) != byte_size(state) or
         not :crypto.hash_equals(expected_state, state) do
      raise RuntimeError, "OAuth state mismatch"
    end

    # Single-use state check (H-20)
    state_hash = :crypto.hash(:sha256, raw_cookie) |> Base.encode16(case: :lower)

    if not Lyn.Auth.Store.first_use?("oauth:#{state_hash}", parsed["exp"]) do
      raise RuntimeError, "OAuth state has already been used"
    end

    token_body =
      %{
        "client_id" => cfg[:client_id] || cfg["client_id"],
        "client_secret" => cfg[:client_secret] || cfg["client_secret"],
        "code" => code,
        "redirect_uri" => cfg[:redirect_uri] || cfg["redirect_uri"],
        "grant_type" => "authorization_code"
      }
      |> then(fn b -> if parsed["v"], do: Map.put(b, "code_verifier", parsed["v"]), else: b end)

    token_url = pdef[:token_url] || pdef["tokenUrl"]

    token_res =
      Outbound.request(:post, token_url,
        headers: [
          {"Accept", "application/json"},
          {"Content-Type", "application/x-www-form-urlencoded"}
        ],
        body: URI.encode_query(token_body),
        timeout: 10.0,
        sender: sender
      )

    token_data = decode_json_response!(token_res, "OAuth token exchange")
    access_token = token_data["access_token"] || raise(RuntimeError, "OAuth response missing access_token")

    user_url = pdef[:user_url] || pdef["userUrl"]

    user_res =
      Outbound.request(:get, user_url,
        headers: [
          {"Authorization", "Bearer #{access_token}"},
          {"Accept", "application/json"},
          {"User-Agent", "Lyn-Elixir-OAuth/0.8"}
        ],
        timeout: 10.0,
        sender: sender
      )

    raw_user = decode_json_response!(user_res, "OAuth userinfo")
    {verified_email, unverified_email} = extract_emails(p, pdef, raw_user, access_token, sender)

    %OAuthUser{
      provider: p,
      id: user_id!(p, raw_user),
      name: raw_user["name"] || raw_user["displayName"] || raw_user["global_name"] || raw_user["username"] || raw_user["login"],
      email: verified_email,
      unverified_email: unverified_email,
      avatar: extract_avatar(p, raw_user),
      access_token: access_token,
      refresh_token: token_data["refresh_token"],
      raw: raw_user
    }
  end

  # Without an id of its own everybody who signs in so would be the same user
  defp user_id!(provider, profile) do
    case if(is_nil(profile["id"]), do: profile["sub"], else: profile["id"]) do
      id when is_integer(id) or is_float(id) -> to_string(id)
      id when is_binary(id) -> if String.trim(id) == "", do: no_id!(provider), else: id
      _ -> no_id!(provider)
    end
  end

  defp no_id!(provider), do: raise(RuntimeError, "OAuth: the profile that #{provider} sent has no id, so nobody can be signed in with it")

  defp extract_emails("github", pdef, raw_user, access_token, sender) do
    emails_url = pdef[:emails_url] || pdef["emailsUrl"]
    given = raw_user["email"]

    case Outbound.request(:get, emails_url,
           headers: [
             {"Authorization", "Bearer #{access_token}"},
             {"Accept", "application/json"},
             {"User-Agent", "Lyn-Elixir-OAuth/0.8"}
           ],
           timeout: 10.0,
           sender: sender
         ) do
      {:ok, %{status: s, body: body}} when s in 200..299 ->
        case JSON.decode(body) do
          {:ok, list} when is_list(list) ->
            primary_ver = Enum.find(list, fn e -> e["primary"] == true and e["verified"] == true end)
            any_ver = Enum.find(list, fn e -> e["verified"] == true end)

            cond do
              primary_ver -> {primary_ver["email"], nil}
              any_ver -> {any_ver["email"], nil}
              true -> {nil, given || (List.first(list) && List.first(list)["email"])}
            end

          _ ->
            {nil, given}
        end

      _ ->
        {nil, given}
    end
  end

  defp extract_emails("google", _pdef, raw_user, _tok, _sender) do
    email = raw_user["email"]
    if raw_user["email_verified"] in [true, "true"], do: {email, nil}, else: {nil, email}
  end

  defp extract_emails("discord", _pdef, raw_user, _tok, _sender) do
    email = raw_user["email"]
    if raw_user["verified"] === true, do: {email, nil}, else: {nil, email}
  end

  # Microsoft common tenant Graph mail/UPN are tenant-controlled, never treated as verified (H-20)
  defp extract_emails("microsoft", _pdef, raw_user, _tok, _sender) do
    given = raw_user["mail"] || raw_user["userPrincipalName"]
    {nil, given}
  end

  defp extract_emails(_custom, pdef, raw_user, _tok, _sender) do
    email = raw_user["email"]
    flag = pdef[:email_verified] || pdef["emailVerified"] || false
    if flag === true or raw_user["email_verified"] in [true, "true"], do: {email, nil}, else: {nil, email}
  end

  defp extract_avatar("discord", %{"id" => id, "avatar" => av}) when is_binary(av) and av != "" do
    "https://cdn.discordapp.com/avatars/#{id}/#{av}.png"
  end

  defp extract_avatar(_, raw) do
    raw["avatar_url"] || raw["picture"] || raw["avatar"]
  end

  defp decode_json_response!({:ok, %{status: status, body: body}}, what) when status in 200..299 do
    case JSON.decode(body) do
      {:ok, map} when is_map(map) -> map
      _ -> raise RuntimeError, "#{what} returned invalid JSON"
    end
  end

  defp decode_json_response!({:ok, %{status: status}}, what) do
    raise RuntimeError, "#{what} failed with HTTP #{status}"
  end

  defp decode_json_response!({:error, reason}, what) do
    raise RuntimeError, "#{what} network error: #{inspect(reason)}"
  end

  defp sign_state(payload, cfg) do
    secret = state_secret!(cfg)
    b64 = JSON.encode!(payload) |> Base.url_encode64(padding: false)
    sig = :crypto.mac(:hmac, :sha256, secret, b64) |> Base.url_encode64(padding: false)
    "#{b64}.#{sig}"
  end

  def verify_state!(cookie_val, expected_provider, cfg) do
    secret = state_secret!(cfg)

    with [b64, b64_sig] <- String.split(cookie_val, "."),
         {:ok, sig} <- Base.url_decode64(b64_sig, padding: false),
         expected_sig = :crypto.mac(:hmac, :sha256, secret, b64),
         true <- byte_size(sig) == byte_size(expected_sig) and :crypto.hash_equals(sig, expected_sig),
         {:ok, raw} <- Base.url_decode64(b64, padding: false),
         {:ok, data} when is_map(data) <- JSON.decode(raw),
         true <- data["typ"] === @state_type,
         true <- data["p"] === expected_provider,
         true <- is_integer(data["exp"]) and data["exp"] >= System.system_time(:second) do
      data
    else
      _ -> raise RuntimeError, "Invalid or expired OAuth state cookie"
    end
  end

  defp state_secret!(cfg) do
    cond do
      s = State.get_global(@ns, :state_secret) ->
        Env.check_secret!(s, "OAuth state secret")

      s = Env.raw("APP_KEY") ->
        Env.check_secret!(s, "APP_KEY")

      true ->
        cs = to_string(cfg[:client_secret] || cfg["client_secret"] || "")
        if cs == "", do: raise(RuntimeError, "OAuth state secret or APP_KEY is required")
        :crypto.hash(:sha256, "lyn-oauth:" <> cs) |> Base.encode16(case: :lower)
    end
  end

  defp get_config!(p) do
    State.get_global(@ns, {:cfg, p}) ||
      raise RuntimeError, "OAuth provider '#{p}' is not configured"
  end

  defp get_provider_def!(p) do
    State.get_global(@ns, {:provider, p}) ||
      Map.get(@builtin_providers, p) ||
      raise RuntimeError, "Unknown OAuth provider '#{p}'"
  end
end
