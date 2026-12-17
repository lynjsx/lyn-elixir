defmodule Lyn.Live.RedisTransport do
  @moduledoc """
  Zero-dependency pure-Elixir RESP2 Redis transport for scale-out `Lyn.Live`
  (INCR sequence, ZADD rolling channel buffer, ZREMRANGEBYRANK, EXPIRE, PUBLISH fan-out).
  """

  defstruct url: "redis://127.0.0.1:6379",
            prefix: "lyn:live",
            max_events: 500,
            ttl_seconds: 3600,
            timeout: 2000,
            hub_url: nil,
            hub_secret: nil

  def new(url \\ "redis://127.0.0.1:6379", opts \\ []) do
    %__MODULE__{
      url: url,
      prefix: Keyword.get(opts, :prefix, "lyn:live"),
      max_events: Keyword.get(opts, :max_events, 500),
      ttl_seconds: Keyword.get(opts, :ttl_seconds, 3600),
      timeout: Keyword.get(opts, :timeout, 2000),
      hub_url: Keyword.get(opts, :hub_url),
      hub_secret: Keyword.get(opts, :hub_secret)
    }
  end

  def encode_resp(args) when is_list(args) do
    head = "*#{length(args)}\r\n"

    body =
      Enum.map_join(args, "", fn arg ->
        s = to_string(arg)
        "$#{byte_size(s)}\r\n#{s}\r\n"
      end)

    head <> body
  end

  def decode_resp(<<"+", rest::binary>>) do
    [line, rem_bin] = String.split(rest, "\r\n", parts: 2)
    {{:ok, line}, rem_bin}
  end

  def decode_resp(<<"-", rest::binary>>) do
    [line, rem_bin] = String.split(rest, "\r\n", parts: 2)
    {{:error, line}, rem_bin}
  end

  def decode_resp(<<":", rest::binary>>) do
    [line, rem_bin] = String.split(rest, "\r\n", parts: 2)
    {{:ok, String.to_integer(line)}, rem_bin}
  end

  def decode_resp(<<"$-1\r\n", rest::binary>>), do: {{:ok, nil}, rest}

  def decode_resp(<<"$", rest::binary>>) do
    [len_s, rem_bin] = String.split(rest, "\r\n", parts: 2)
    len = String.to_integer(len_s)
    <<val::binary-size(^len), "\r\n", tail::binary>> = rem_bin
    {{:ok, val}, tail}
  end

  def decode_resp(<<"*-1\r\n", rest::binary>>), do: {{:ok, nil}, rest}

  def decode_resp(<<"*", rest::binary>>) do
    [cnt_s, rem_bin] = String.split(rest, "\r\n", parts: 2)
    cnt = String.to_integer(cnt_s)
    decode_resp_array(cnt, rem_bin, [])
  end

  defp decode_resp_array(0, rest, acc), do: {{:ok, Enum.reverse(acc)}, rest}

  defp decode_resp_array(n, bin, acc) do
    {{:ok, item}, rest} = decode_resp(bin)
    decode_resp_array(n - 1, rest, [item | acc])
  end

  def publish(%__MODULE__{} = r, channel, event, payload, now \\ nil) do
    ts = now || System.system_time(:second)
    {:ok, id} = command(r, ["INCR", "#{r.prefix}:seq"])
    ev_json = JSON.encode!(%{"id" => id, "channel" => channel, "event" => event, "payload" => payload, "createdAt" => ts})
    ch_key = "#{r.prefix}:ch:#{channel}"
    _ = command(r, ["ZADD", ch_key, Integer.to_string(id), ev_json])
    _ = command(r, ["ZREMRANGEBYRANK", ch_key, "0", Integer.to_string(-(r.max_events + 1))])
    _ = command(r, ["EXPIRE", ch_key, Integer.to_string(r.ttl_seconds)])
    _ = command(r, ["PUBLISH", "#{r.prefix}:pubsub:#{channel}", ev_json])
    id
  end

  def latest_cursor(%__MODULE__{} = r) do
    case command(r, ["GET", "#{r.prefix}:seq"]) do
      {:ok, nil} -> 0
      {:ok, s} -> String.to_integer(to_string(s))
      _ -> 0
    end
  end

  def since(%__MODULE__{} = r, channels, after_id \\ 0, limit \\ 50) do
    lim = min(200, max(1, trunc(limit)))
    cursor = latest_cursor(r)

    events =
      channels
      |> Enum.flat_map(fn ch ->
        case command(r, ["ZRANGEBYSCORE", "#{r.prefix}:ch:#{ch}", "(#{after_id}", "+inf", "LIMIT", "0", Integer.to_string(lim)]) do
          {:ok, list} when is_list(list) ->
            Enum.flat_map(list, fn raw ->
              case JSON.decode(raw) do
                {:ok, m} when is_map(m) -> [m]
                _ -> []
              end
            end)

          _ ->
            []
        end
      end)
      |> Enum.sort_by(& &1["id"])
      |> Enum.take(lim)

    max_ev = events |> Enum.map(& &1["id"]) |> Enum.max(fn -> after_id end)
    %{"cursor" => max(cursor, max_ev), "events" => events}
  end

  def command(%__MODULE__{url: url, timeout: timeout}, args) do
    uri = URI.parse(url)
    host = String.to_charlist(uri.host || "127.0.0.1")
    port = uri.port || 6379
    tls? = uri.scheme in ["rediss", "tls"]

    {mod, sock} =
      if tls? do
        :ssl.start()
        {:ok, s} = :ssl.connect(host, port, [:binary, {:active, false}] ++ Lyn.Http.Outbound.ssl_opts(uri.host), timeout)
        {:ssl, s}
      else
        {:ok, s} = :gen_tcp.connect(host, port, [:binary, {:active, false}], timeout)
        {:gen_tcp, s}
      end

    try do
      if is_binary(uri.userinfo) and uri.userinfo != "" do
        auth_args =
          case String.split(uri.userinfo, ":", parts: 2) do
            ["", pass] -> ["AUTH", pass]
            [user, pass] -> ["AUTH", user, pass]
            [pass] -> ["AUTH", pass]
          end

        :ok = mod.send(sock, encode_resp(auth_args))
        _ = read_resp_from_sock(mod, sock, timeout)
      end

      if is_binary(uri.path) and uri.path not in ["", "/"] do
        db = String.trim_leading(uri.path, "/")
        :ok = mod.send(sock, encode_resp(["SELECT", db]))
        _ = read_resp_from_sock(mod, sock, timeout)
      end

      :ok = mod.send(sock, encode_resp(args))
      read_resp_from_sock(mod, sock, timeout)
    after
      mod.close(sock)
    end
  end

  defp read_resp_from_sock(mod, sock, timeout) do
    case mod.recv(sock, 0, timeout) do
      {:ok, data} -> elem(decode_resp(data), 0)
      {:error, reason} -> {:error, reason}
    end
  end
end

defmodule Lyn.Live.MercureTransport do
  @moduledoc """
  Zero-dependency Mercure hub transport with pure-Elixir RFC 7519 HS256 JWT signing
  and `Lyn.Http.Outbound` publishing (H-31).
  """

  alias Lyn.Http.Outbound
  alias Lyn.State

  defstruct hub_url: nil,
            publisher_key: nil,
            subscriber_key: nil,
            topic_prefix: "https://lyn.local/live/",
            private_updates: true,
            http_sender: nil

  def new(hub_url, publisher_key, opts \\ []) do
    %__MODULE__{
      hub_url: hub_url,
      publisher_key: publisher_key,
      subscriber_key: Keyword.get(opts, :subscriber_key, publisher_key),
      topic_prefix: Keyword.get(opts, :topic_prefix, "https://lyn.local/live/"),
      private_updates: Keyword.get(opts, :private_updates, true),
      http_sender: Keyword.get(opts, :http_sender)
    }
  end

  def sign_jwt(claims, secret) when is_map(claims) and is_binary(secret) do
    hdr = JSON.encode!(%{"alg" => "HS256", "typ" => "JWT"}) |> Base.url_encode64(padding: false)
    pay = JSON.encode!(claims) |> Base.url_encode64(padding: false)
    sig = :crypto.mac(:hmac, :sha256, secret, "#{hdr}.#{pay}") |> Base.url_encode64(padding: false)
    "#{hdr}.#{pay}.#{sig}"
  end

  def verify_jwt(token, secret) when is_binary(token) and is_binary(secret) do
    with [hdr_b64, pay_b64, sig_b64] <- String.split(token, "."),
         {:ok, sig} <- Base.url_decode64(sig_b64, padding: false),
         expected = :crypto.mac(:hmac, :sha256, secret, "#{hdr_b64}.#{pay_b64}"),
         true <- byte_size(sig) == byte_size(expected) and :crypto.hash_equals(sig, expected),
         {:ok, pay_raw} <- Base.url_decode64(pay_b64, padding: false),
         {:ok, claims} when is_map(claims) <- JSON.decode(pay_raw) do
      if is_integer(claims["exp"]) and claims["exp"] < System.system_time(:second), do: nil, else: claims
    else
      _ -> nil
    end
  end

  def publish(%__MODULE__{} = m, channel, event, payload, now \\ nil) do
    ts = now || System.system_time(:second)
    seq = System.unique_integer([:monotonic, :positive])
    topic = m.topic_prefix <> URI.encode_www_form(channel)
    jwt = sign_jwt(%{"mercure" => %{"publish" => [topic]}, "exp" => ts + 60}, m.publisher_key)

    ev = %{"id" => seq, "channel" => channel, "event" => event, "payload" => payload, "createdAt" => ts}
    form = %{"topic" => topic, "data" => JSON.encode!(ev), "id" => "#{seq}-#{:crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)}"}
    form = if m.private_updates, do: Map.put(form, "private", "on"), else: form

    case Outbound.request(:post, m.hub_url,
           headers: [
             {"Authorization", "Bearer #{jwt}"},
             {"Content-Type", "application/x-www-form-urlencoded"}
           ],
           body: URI.encode_query(form),
           sender: m.http_sender,
           allow_hosts: [m.hub_url]
         ) do
      {:ok, %{status: s}} when s in 200..299 ->
        buf = State.get_global(:mercure_ring, m.hub_url, [])
        State.put_global(:mercure_ring, m.hub_url, Enum.take(buf ++ [ev], -250))
        seq

      {:ok, %{status: s}} ->
        raise RuntimeError, "Mercure publish failed with HTTP #{s}"

      {:error, r} ->
        raise RuntimeError, "Mercure publish error: #{inspect(r)}"
    end
  end

  def latest_cursor(%__MODULE__{hub_url: u}) do
    case State.get_global(:mercure_ring, u, []) do
      [] -> 0
      list -> list |> List.last() |> Map.get("id", 0)
    end
  end

  def since(%__MODULE__{hub_url: u} = m, channels, after_id \\ 0, limit \\ 50) do
    ch_set = MapSet.new(channels)

    events =
      State.get_global(:mercure_ring, u, [])
      |> Enum.filter(fn ev -> ev["id"] > after_id and MapSet.member?(ch_set, ev["channel"]) end)
      |> Enum.take(min(200, max(1, trunc(limit))))

    %{"cursor" => max(latest_cursor(m), after_id), "events" => events}
  end

  def hub_connection_for(%__MODULE__{} = m, channels, ttl_seconds \\ 300) do
    topics = Enum.map(channels, &(m.topic_prefix <> URI.encode_www_form(&1)))
    token = sign_jwt(%{"mercure" => %{"subscribe" => topics}, "exp" => System.system_time(:second) + ttl_seconds}, m.subscriber_key)
    topic_qs = Enum.map_join(topics, "&", fn t -> "topic=#{URI.encode_www_form(t)}" end)
    %{"hub" => m.hub_url, "token" => token, "hubUrl" => "#{m.hub_url}?#{topic_qs}&authorization=#{URI.encode_www_form(token)}"}
  end
end

defmodule Lyn.Live do
  @moduledoc """
  Realtime `live()` subscriptions (H-19):
  - Deny-by-default channel authorization (`channel/3` guards must return `=== true`).
  - Automatic SQL table & row-ID tracking during SSR (`track_reads/1` + `record_read/2`).
  - Transaction-safe `notify_table/4` stripping sensitive `where` values.
  - Pluggable SQL, Redis RESP2 (`use_redis/2`), Mercure (`use_mercure/3`), and Push Hub (`use_hub/2`).
  """

  alias Lyn.Db
  alias Lyn.Db.{Query, Schema, Table}
  alias Lyn.Live.{MercureTransport, RedisTransport}
  alias Lyn.State

  @ns :live
  @path "/_lyn/live"
  @events_table "_lyn_live_events"
  @default_retention 3600

  def path, do: @path
  def events_table, do: @events_table

  def ensure_table(connection \\ "default") do
    Schema.create(
      @events_table,
      fn t ->
        t
        |> Table.id()
        |> Table.string("channel", 191)
        |> Table.string("event", 64)
        |> Table.default("change")
        |> Table.text("payload")
        |> Table.nullable()
        |> Table.integer("created_at")
        |> Table.index(["channel", "id"])
        |> Table.index(["created_at"])
      end,
      if_not_exists: true,
      connection: connection
    )
  end

  def channel(pattern, guard, opts \\ []) when is_binary(pattern) and is_function(guard) do
    watch? = Keyword.get(opts, :watch, true)
    {regex, param_names} = compile_channel_pattern(pattern)
    entry = %{pattern: pattern, regex: regex, params: param_names, guard: guard}
    list = State.get_global(@ns, :channels, [])
    State.put_global(@ns, :channels, list ++ [entry])

    if watch? do
      base = pattern |> String.split(":", parts: 2) |> hd()

      if base != "" and base != "job" and Regex.match?(~r/^[A-Za-z_][A-Za-z0-9_]*\z/, base) do
        watch(base)
      end
    end

    :ok
  end

  def can_subscribe?(ch, user \\ nil)

  def can_subscribe?(ch, user) when is_binary(ch) do
    cond do
      ch == "" or byte_size(ch) > 191 or Regex.match?(~r/[\x00-\x1F\x7F]/, ch) ->
        false

      true ->
        State.get_global(@ns, :channels, [])
        |> Enum.any?(fn entry ->
          case Regex.run(entry.regex, ch) do
            [_full | captures] ->
              args = [user | captures]

              res =
                case :erlang.fun_info(entry.guard, :arity) do
                  {:arity, 0} -> entry.guard.()
                  {:arity, 1} -> entry.guard.(user)
                  {:arity, n} -> apply(entry.guard, Enum.take(args, n))
                end

              # H-19: Strict === true only!
              res === true

            nil ->
              false
          end
        end)
    end
  end

  def can_subscribe?(_, _), do: false

  def has_channels?, do: State.get_global(@ns, :channels, []) != []

  def has_channel_matching?(ch) when is_binary(ch) do
    Enum.any?(State.get_global(@ns, :channels, []), &Regex.match?(&1.regex, ch))
  end

  def watch(tables, mapper \\ nil) do
    tbls = List.wrap(tables) |> Enum.map(&to_string/1)
    watchers = State.get_global(@ns, :watchers, %{})

    updated =
      Enum.reduce(tbls, watchers, fn t, acc ->
        Map.update(acc, t, [mapper], fn list -> if mapper in list, do: list, else: list ++ [mapper] end)
      end)

    State.put_global(@ns, :watchers, updated)
    :ok
  end

  def has_watchers?, do: map_size(State.get_global(@ns, :watchers, %{})) > 0
  def watching?(table), do: Map.has_key?(State.get_global(@ns, :watchers, %{}), to_string(table))

  def tracking_reads?, do: State.pget(:lyn_live_track) != nil

  def track_reads(fun) when is_function(fun, 0) do
    prev = State.pget(:lyn_live_track)
    State.pput(:lyn_live_track, [])

    try do
      result = fun.()
      channels = State.pget(:lyn_live_track, []) |> Enum.uniq()
      {result, channels}
    after
      if prev, do: State.pput(:lyn_live_track, prev), else: State.pdelete(:lyn_live_track)
    end
  end

  def record_read(table, where_map \\ %{}) when is_binary(table) do
    if tracking_reads?() do
      row_id = Map.get(where_map, "id")
      row_ch = if row_id != nil, do: "#{table}:#{row_id}", else: nil

      ch =
        if row_ch != nil and has_channel_matching?(row_ch) do
          row_ch
        else
          table
        end

      cur = State.pget(:lyn_live_track, [])
      unless ch in cur, do: State.pput(:lyn_live_track, cur ++ [ch])
    end

    :ok
  end

  def notify_table(table, action, context \\ %{}, connection \\ "default") do
    watchers = State.get_global(@ns, :watchers, %{})

    case Map.get(watchers, to_string(table)) do
      nil ->
        :ok

      mappers ->
        # Strip `where` filter values from public payload so emails/tokens never leak
        safe_payload = Map.delete(context, "where") |> Map.put("table", table) |> Map.put("action", action)
        row_id = Map.get(context, "id") || get_in(context, ["where", "id"])

        channels =
          mappers
          |> Enum.flat_map(fn
            nil ->
              row_ch = if row_id != nil, do: "#{table}:#{row_id}", else: nil
              if row_ch != nil and has_channel_matching?(row_ch), do: [table, row_ch], else: [table]

            mapper when is_function(mapper, 3) ->
              case mapper.(table, action, context) do
                nil -> []
                list when is_list(list) -> list
                one -> [to_string(one)]
              end
          end)
          |> Enum.uniq()

        Enum.each(channels, fn ch ->
          try do
            if Db.in_transaction?(connection) and external_transport?() do
              Db.after_commit(fn -> publish(ch, safe_payload, action, connection) end, connection)
            else
              publish(ch, safe_payload, action, connection)
            end
          rescue
            _ -> :ok
          end
        end)

        :ok
    end
  end

  def publish(channel, payload \\ nil, event \\ "change", connection \\ "default", now \\ nil) do
    ts = now || System.system_time(:second)

    case State.get_global(@ns, :transport) do
      %RedisTransport{} = r ->
        RedisTransport.publish(r, channel, event, payload, ts)

      %MercureTransport{} = m ->
        MercureTransport.publish(m, channel, event, payload, ts)

      nil ->
        ensure_table(connection)

        id =
          Db.table(@events_table, connection)
          |> Query.insert_get_id(%{
            "channel" => to_string(channel),
            "event" => to_string(event),
            "payload" => if(is_nil(payload), do: nil, else: JSON.encode!(payload)),
            "created_at" => ts
          })
          |> String.to_integer()

        maybe_auto_prune(connection, ts)
        notify_hub_if_configured(id, channel, event, payload)
        id
    end
  end

  def latest_cursor(connection \\ "default") do
    case State.get_global(@ns, :transport) do
      %RedisTransport{} = r ->
        RedisTransport.latest_cursor(r)

      %MercureTransport{} = m ->
        MercureTransport.latest_cursor(m)

      nil ->
        if Db.has_connection?(connection) and Schema.has_table?(@events_table, connection) do
          row = Db.select_one("SELECT MAX(id) AS m FROM \"#{@events_table}\"", [], connection)
          (row && row["m"]) || 0
        else
          0
        end
    end
  end

  def since(channels, after_id \\ 0, limit \\ 50, connection \\ "default") when is_list(channels) do
    lim = min(200, max(1, trunc(limit)))

    case State.get_global(@ns, :transport) do
      %RedisTransport{} = r ->
        RedisTransport.since(r, channels, after_id, lim)

      %MercureTransport{} = m ->
        MercureTransport.since(m, channels, after_id, lim)

      nil ->
        if not Db.has_connection?(connection) or not Schema.has_table?(@events_table, connection) do
          %{"cursor" => after_id, "events" => []}
        else
          rows =
            Db.table(@events_table, connection)
            |> Query.where_in("channel", channels)
            |> Query.where("id", ">", after_id)
            |> Query.order_by("id", "ASC")
            |> Query.limit(lim)
            |> Query.get()

          events =
            Enum.map(rows, fn r ->
              %{
                "id" => r["id"],
                "channel" => r["channel"],
                "event" => r["event"],
                "payload" => r["payload"] && (case JSON.decode(r["payload"]) do {:ok, v} -> v; _ -> r["payload"] end),
                "createdAt" => r["created_at"]
              }
            end)

          cursor = max(latest_cursor(connection), after_id)
          %{"cursor" => cursor, "events" => events}
        end
    end
  end

  def prune(older_than_seconds \\ @default_retention, connection \\ "default", now \\ nil) do
    ts = now || System.system_time(:second)

    if Db.has_connection?(connection) and Schema.has_table?(@events_table, connection) do
      Db.table(@events_table, connection)
      |> Query.where("created_at", "<=", ts - older_than_seconds)
      |> Query.delete()
    else
      0
    end
  end

  def use_redis(url \\ "redis://127.0.0.1:6379", opts \\ []) do
    State.put_global(@ns, :transport, RedisTransport.new(url, opts))
    :ok
  end

  def use_mercure(hub_url, publisher_key, opts \\ []) do
    State.put_global(@ns, :transport, MercureTransport.new(hub_url, publisher_key, opts))
    :ok
  end

  def use_hub(url, secret \\ nil) do
    State.put_global(@ns, :hub, %{url: url, secret: secret})
    :ok
  end

  def sign_token(channels, ttl_seconds \\ 300, now \\ nil) do
    hub = State.get_global(@ns, :hub) || raise(RuntimeError, "Live hub is not configured")
    secret = hub.secret || raise(RuntimeError, "Live hub secret is required")
    exp = (now || System.system_time(:second)) + max(1, trunc(ttl_seconds))
    b64 = JSON.encode!(%{"channels" => channels, "exp" => exp}) |> Base.url_encode64(padding: false)
    sig = :crypto.mac(:hmac, :sha256, secret, b64) |> Base.url_encode64(padding: false)
    "#{b64}.#{sig}"
  end

  def verify_token(token, now \\ nil) when is_binary(token) do
    ts = now || System.system_time(:second)

    with %{secret: secret} when is_binary(secret) <- State.get_global(@ns, :hub),
         [b64, b64_sig] <- String.split(token, "."),
         {:ok, sig} <- Base.url_decode64(b64_sig, padding: false),
         expected = :crypto.mac(:hmac, :sha256, secret, b64),
         true <- byte_size(sig) == byte_size(expected) and :crypto.hash_equals(sig, expected),
         {:ok, raw} <- Base.url_decode64(b64, padding: false),
         {:ok, %{"channels" => chs, "exp" => exp}} when is_list(chs) and is_integer(exp) and exp >= ts <- JSON.decode(raw) do
      chs
    else
      _ -> nil
    end
  end

  def hub_connection_for(channels, ttl_seconds \\ 300) do
    case State.get_global(@ns, :transport) do
      %MercureTransport{} = m ->
        MercureTransport.hub_connection_for(m, channels, ttl_seconds)

      _ ->
        case State.get_global(@ns, :hub) do
          %{url: url, secret: secret} when is_binary(url) and url != "" ->
            tok = if is_binary(secret) and secret != "", do: sign_token(channels, ttl_seconds), else: nil
            base = %{"hub" => url}
            if tok, do: Map.put(base, "token", tok), else: base

          _ ->
            nil
        end
    end
  end

  def reset do
    State.clear_global(@ns)
    State.pdelete(:lyn_live_track)
    :ok
  end

  defp external_transport?, do: State.get_global(@ns, :transport) != nil

  defp compile_channel_pattern(pattern) do
    params = Regex.scan(~r/\{([A-Za-z_][A-Za-z0-9_]*)\}/, pattern) |> Enum.map(fn [_, p] -> p end)

    re_str =
      pattern
      |> Regex.escape()
      |> then(&Regex.replace(~r/\\\{[A-Za-z_][A-Za-z0-9_]*\\\}/, &1, "([^/:]+)"))
      |> String.replace("\\*", "([^/:]+)")

    {Regex.compile!("^#{re_str}\\z"), params}
  end

  defp maybe_auto_prune(conn, now) do
    last = State.get_global(@ns, {:last_prune, conn}, 0)

    if now - last >= 60 do
      State.put_global(@ns, {:last_prune, conn}, now)
      _ = prune(@default_retention, conn, now)
    end
  end

  defp notify_hub_if_configured(id, channel, event, payload) do
    case State.get_global(@ns, :hub) do
      %{url: url, secret: secret} when is_binary(url) and url != "" ->
        hdrs = [{"Content-Type", "application/json"}]
        hdrs = if is_binary(secret), do: [{"X-Lyn-Live-Secret", secret} | hdrs], else: hdrs

        _ =
          Lyn.Http.Outbound.request(:post, String.trim_trailing(url, "/") <> "/publish",
            headers: hdrs,
            body: JSON.encode!(%{"id" => id, "channel" => channel, "event" => event, "payload" => payload}),
            timeout: 0.25,
            allow_hosts: [url]
          )

      _ ->
        :ok
    end
  end
end
