defmodule Lyn.Service.ServiceAuth do
  @moduledoc """
  Hardened microservice-to-microservice authentication (H-03, H-16, H-18):
  - HMAC-SHA256 using `INTERNAL_SERVICE_KEY` (explicitly NEVER `APP_KEY`, >= 32 bytes in prod).
  - Native Erlang/OTP Ed25519 asymmetric signing (`ed25519.<b64payload>.<b64sig>`) with per-caller public keys.
  - 60s TTL + 30s leeway, binds `typ: "service"`, `aud`, `svc`, `bh` (SHA-256 of body), and `jti`.
  - Single-use replay cache ON BY DEFAULT (`prevent_replay/1` / `allow_replay/0`).
  """

  alias Lyn.Auth
  alias Lyn.Config.Env
  alias Lyn.Http.Request
  alias Lyn.State

  @ns :service_auth
  @ttl 60
  @ed25519_prefix "ed25519."

  def ttl, do: @ttl

  @doc "Generates an Ed25519 keypair as base64-encoded strings `%{public_key, private_key}`."
  def generate_keypair do
    {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
    %{public_key: Base.encode64(pub), private_key: Base.encode64(priv)}
  end

  def use_keys(signing_key_b64, public_keys \\ %{}) do
    State.put_global(@ns, :ed25519_priv, signing_key_b64)
    State.put_global(@ns, :ed25519_pubs, normalize_public_keys(public_keys))
    :ok
  end

  def prevent_replay(store \\ :default) do
    State.put_global(@ns, :replay_enabled, true)
    State.put_global(@ns, :replay_store, store)
    :ok
  end

  def allow_replay do
    State.put_global(@ns, :replay_enabled, false)
    :ok
  end

  def replay_enabled?, do: State.get_global(@ns, :replay_enabled, true)

  def issue(target_service, body, opts \\ []) when is_binary(target_service) and is_binary(body) do
    caller = Keyword.get(opts, :caller) || Lyn.Service.Mesh.self_name() || "gateway"
    user = Keyword.get(opts, :user)
    ip = Keyword.get(opts, :ip)
    now = System.system_time(:second)
    jti = :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
    body_hash = :crypto.hash(:sha256, body) |> Base.encode16(case: :lower)

    claims =
      %{
        "typ" => Auth.token_service(),
        "aud" => target_service,
        "svc" => caller,
        "bh" => body_hash,
        "jti" => jti,
        "iat" => now,
        "exp" => now + @ttl
      }
      |> then(fn c -> if is_binary(ip) and Request.valid_ip?(ip), do: Map.put(c, "ip", ip), else: c end)
      |> then(fn c -> if Keyword.get(opts, :console, false), do: Map.put(c, "console", true), else: c end)
      |> then(fn c ->
        if is_map(user) do
          clean = Auth.strip_password(user)
          c |> Map.put("user", clean) |> Map.put("sub", clean["id"])
        else
          c
        end
      end)

    case signing_private_key() do
      priv_b64 when is_binary(priv_b64) and priv_b64 != "" ->
        priv = Base.decode64!(priv_b64)
        b64_payload = JSON.encode!(claims) |> Base.url_encode64(padding: false)
        msg = @ed25519_prefix <> b64_payload
        sig = :crypto.sign(:eddsa, :none, msg, [priv, :ed25519]) |> Base.url_encode64(padding: false)
        "#{msg}.#{sig}"

      _ ->
        key = service_hmac_key!()
        Auth.issue_token(claims, ttl: @ttl, secret: key, type: Auth.token_service(), audience: target_service)
    end
  end

  def verify_request(%Request{} = req, opts \\ []) do
    audience = Keyword.get(opts, :audience) || Lyn.Service.Mesh.self_name()
    allowed_services = Keyword.get(opts, :allowed_services)

    case Request.bearer_token(req) do
      nil ->
        {:error, 401, "Missing service authorization token"}

      token ->
        verify_token(token, req.body, audience: audience, allowed_services: allowed_services)
    end
  end

  def verify_token(token, body, opts \\ []) when is_binary(token) and is_binary(body) do
    audience = Keyword.get(opts, :audience)
    allowed_services = Keyword.get(opts, :allowed_services)
    pubs = configured_public_keys()

    verified =
      cond do
        String.starts_with?(token, @ed25519_prefix) ->
          verify_ed25519(token, pubs, audience)

        map_size(pubs) > 0 ->
          # When asymmetric public keys are configured, HMAC tokens are strictly rejected (H-18)
          {:error, 401, "Ed25519 service token required"}

        true ->
          case service_hmac_key() do
            nil ->
              {:error, 401, "INTERNAL_SERVICE_KEY is not configured"}

            key ->
              try do
                Env.check_secret!(key, "INTERNAL_SERVICE_KEY")

                case Auth.verify_token(token, secret: key, type: Auth.token_service(), audience: audience) do
                  nil -> {:error, 401, "Invalid or expired service token"}
                  claims -> {:ok, claims}
                end
              rescue
                _ -> {:error, 401, "Invalid service key configuration"}
              end
          end
      end

    with {:ok, claims} <- verified,
         :ok <- check_caller(claims, allowed_services),
         :ok <- check_body_hash(claims, body),
         :ok <- check_replay(claims) do
      {:ok, claims}
    end
  end

  defp verify_ed25519(token, pubs, expected_aud) do
    with ["ed25519", b64_payload, b64_sig] <- String.split(token, "."),
         {:ok, sig} <- Base.url_decode64(b64_sig, padding: false),
         {:ok, raw} <- Base.url_decode64(b64_payload, padding: false),
         {:ok, claims} when is_map(claims) <- JSON.decode(raw),
         true <- claims["typ"] === Auth.token_service(),
         true <- is_nil(expected_aud) or claims["aud"] === expected_aud,
         now = System.system_time(:second),
         leeway = Auth.clock_leeway(),
         true <- is_integer(claims["exp"]) and claims["exp"] + leeway >= now,
         true <- is_integer(claims["iat"]) and claims["iat"] - leeway <= now,
         svc when is_binary(svc) and svc != "" <- claims["svc"],
         key_list when is_list(key_list) and key_list != [] <- Map.get(pubs, svc) do
      msg = @ed25519_prefix <> b64_payload

      valid? =
        Enum.any?(key_list, fn pub_b64 ->
          case Base.decode64(pub_b64) do
            {:ok, pub} -> :crypto.verify(:eddsa, :none, msg, sig, [pub, :ed25519])
            _ -> false
          end
        end)

      if valid?, do: {:ok, claims}, else: {:error, 401, "Invalid Ed25519 service signature"}
    else
      _ -> {:error, 401, "Invalid or expired Ed25519 service token"}
    end
  end

  defp check_caller(claims, allowed_services) do
    svc = claims["svc"]

    cond do
      not is_binary(svc) or svc == "" ->
        {:error, 401, "Service token missing caller 'svc' claim"}

      is_list(allowed_services) and not (svc in allowed_services) ->
        {:error, 403, "Caller service '#{svc}' is not permitted"}

      true ->
        :ok
    end
  end

  defp check_body_hash(claims, body) do
    expected = :crypto.hash(:sha256, body) |> Base.encode16(case: :lower)
    got = claims["bh"]

    if is_binary(got) and byte_size(got) == byte_size(expected) and :crypto.hash_equals(got, expected) do
      :ok
    else
      {:error, 401, "Service token body hash mismatch"}
    end
  end

  defp check_replay(claims) do
    if not replay_enabled?() do
      :ok
    else
      jti = claims["jti"]
      exp = (claims["exp"] || System.system_time(:second) + @ttl) + Auth.clock_leeway()

      if not is_binary(jti) or jti == "" do
        {:error, 401, "Service token missing jti"}
      else
        case State.get_global(@ns, :replay_store, :default) do
          fun when is_function(fun, 2) ->
            if fun.(jti, exp) === true, do: :ok, else: {:error, 401, "Service token replay detected"}

          _ ->
            # (where Lyn.Auth.keep_in/1 says)
            if Lyn.Auth.Store.first_use?("svc:#{jti}", exp) do
              :ok
            else
              {:error, 401, "Service token replay detected"}
            end
        end
      end
    end
  end

  @doc "Whether this service can sign what it asks of others: it has a key of its own, or one they share."
  def signs?, do: signing_private_key() != nil or service_hmac_key() not in [nil, ""]

  defp signing_private_key do
    State.get_global(@ns, :ed25519_priv) || Env.raw("LYN_SERVICE_SIGNING_KEY")
  end

  defp configured_public_keys do
    case State.get_global(@ns, :ed25519_pubs) do
      m when is_map(m) and map_size(m) > 0 ->
        m

      _ ->
        case Env.raw("LYN_SERVICE_PUBLIC_KEYS") do
          s when is_binary(s) and s != "" ->
            s
            |> String.split(",", trim: true)
            |> Enum.reduce(%{}, fn entry, acc ->
              case String.split(String.trim(entry), ":", parts: 2) do
                [caller, pub] -> Map.update(acc, String.trim(caller), [String.trim(pub)], &(&1 ++ [String.trim(pub)]))
                _ -> acc
              end
            end)

          _ ->
            %{}
        end
    end
  end

  defp normalize_public_keys(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), List.wrap(v)} end)
  end

  defp service_hmac_key do
    State.get_global(@ns, :hmac_key) || Env.raw("INTERNAL_SERVICE_KEY")
  end

  defp service_hmac_key! do
    key = service_hmac_key() || ""
    Env.check_secret!(key, "INTERNAL_SERVICE_KEY")
  end

  def reset do
    State.clear_global(@ns)
    :ets.delete_all_objects(State.replay_table())
    :ok
  end
end

defmodule Lyn.Service.Mesh do
  @moduledoc """
  Microservice `--split` mesh coordinator: round-robin load balancing, automatic failover
  with a fresh signed `ServiceAuth` token on every retry (H-18), hop loop protection,
  and `LYN_SERVICE` / `LYN_SPLIT_SERVICES` bootstrapping.
  """

  alias Lyn.Auth
  alias Lyn.Config.Env
  alias Lyn.Http.{Outbound, Request}
  alias Lyn.Service.ServiceAuth
  alias Lyn.State

  @ns :mesh
  @max_hops 4
  @timeout 15.0

  @doc "The seconds that another service has to answer."
  def timeout, do: @timeout

  def configure(self_name, services, opts \\ []) when is_map(services) do
    State.put_global(@ns, :self_name, self_name && to_string(self_name))

    norm =
      Map.new(services, fn {k, v} ->
        urls = v |> List.wrap() |> Enum.map(&String.trim_trailing(to_string(&1), "/"))
        {to_string(k), urls}
      end)

    State.put_global(@ns, :services, norm)
    if sender = Keyword.get(opts, :http_sender), do: State.put_global(@ns, :http_sender, sender)
    :ok
  end

  def boot_from_env do
    if not State.get_global(@ns, :booted_env, false) do
      svc = Env.raw("LYN_SERVICE")
      split_json = Env.raw("LYN_SPLIT_SERVICES")

      if is_binary(svc) and svc != "" do
        State.put_global(@ns, :self_name, svc)
      end

      if is_binary(split_json) and split_json != "" do
        case JSON.decode(split_json) do
          {:ok, map} when is_map(map) ->
            configure(self_name(), map)

          _ ->
            :ok
        end
      end

      State.put_global(@ns, :booted_env, true)
    end

    :ok
  end

  def self_name, do: State.get_global(@ns, :self_name)
  def services, do: State.get_global(@ns, :services, %{})
  def set_current_hop(hop) when is_integer(hop), do: State.pput(:lyn_mesh_hop, hop)
  def current_hop, do: State.pget(:lyn_mesh_hop, 0)

  def should_forward?(target_service) when is_binary(target_service) do
    target_service != self_name() and Map.has_key?(services(), target_service)
  end

  def forward_rpc(target_service, fn_name, args, %Request{} = req, opts \\ []) do
    hop = current_hop()

    if hop >= @max_hops do
      {:error, 502, "Microservice mesh hop limit exceeded", nil}
    else
      urls = Map.get(services(), target_service, [])

      if urls == [] do
        {:error, 503, "No instances available for service '#{target_service}'", nil}
      else
        ordered = rotate_round_robin(target_service, urls)
        body = JSON.encode!(%{"fn" => fn_name, "args" => args})
        try_instances(ordered, target_service, body, hop + 1, req, opts)
      end
    end
  end

  defp try_instances([], target_service, _body, _hop, _req, _opts) do
    {:error, 503, "All instances of service '#{target_service}' failed", nil}
  end

  defp try_instances([base_url | rest], target_service, body, hop, req, opts) do
    # H-18: Issue a fresh signed token (new jti) for EVERY attempt including failover retries!
    token =
      ServiceAuth.issue(target_service, body,
        caller: self_name() || "gateway",
        user: Auth.user(),
        ip: req.ip,
        console: Keyword.get(opts, :console, false)
      )

    url = "#{base_url}/_lyn/rpc"
    sender = State.get_global(@ns, :http_sender)

    case Outbound.request(:post, url,
           headers: [
             {"Content-Type", "application/json"},
             {"Accept", "application/json"},
             {"X-Lyn-Rpc", "1"},
             {"X-Lyn-Hop", Integer.to_string(hop)},
             {"Authorization", "Bearer #{token}"}
           ],
           body: body,
           # Where services are is the operator's configuration: these addresses and no others
           allow_hosts: [base_url],
           timeout: @timeout,
           sender: sender
         ) do
      {:ok, %{status: status, body: resp_body}} when status in 200..499 ->
        case JSON.decode(resp_body) do
          {:ok, %{"ok" => true, "result" => res}} ->
            {:ok, res}

          {:ok, %{"ok" => false, "error" => msg} = m} ->
            {:error, status, msg, Map.get(m, "data")}

          _ ->
            {:error, status, "Invalid response from service '#{target_service}'", nil}
        end

      _ ->
        try_instances(rest, target_service, body, hop, req, opts)
    end
  end

  defp rotate_round_robin(svc, urls) do
    idx = State.get_global(@ns, {:rr, svc}, 0)
    State.put_global(@ns, {:rr, svc}, rem(idx + 1, length(urls)))
    {left, right} = Enum.split(urls, rem(idx, length(urls)))
    right ++ left
  end

  def discover_services(project) do
    project
    |> Lyn.Project.units()
    |> Enum.flat_map(& &1.server_functions)
    |> Enum.filter(&(is_binary(&1.service) and &1.service != ""))
    |> Enum.group_by(& &1.service, & &1.fqn)
  end

  def reset do
    State.clear_global(@ns)
    State.pdelete(:lyn_mesh_hop)
    :ok
  end
end
