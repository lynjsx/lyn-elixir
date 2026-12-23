defmodule Lyn.Live.RedisTransport do
  @moduledoc """
  Zero-dependency pure-Elixir RESP2 Redis transport for scale-out `Lyn.Live`
  (INCR sequence, ZADD rolling channel buffer, ZREMRANGEBYRANK, EXPIRE, PUBLISH fan-out).
  """

  alias Lyn.Redis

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

  defdelegate encode_resp(args), to: Redis, as: :encode
  defdelegate decode_resp(bin), to: Redis, as: :decode
  def command(%__MODULE__{} = r, args), do: Redis.command(r.url, args, timeout: r.timeout)

  # In one step, so that nobody sees event 6 while event 5 is still on its way, and then never asks for 5 again. Numbers are
  # never below the clock's milliseconds: when Redis was emptied, pages that are open go on from the last number they saw
  @publish """
  local id = redis.call('INCR', KEYS[1])
  if id < tonumber(ARGV[5]) then
    id = tonumber(ARGV[5])
    redis.call('SET', KEYS[1], ARGV[5])
  end
  local event = '{"id":' .. string.format('%.0f', id) .. ',' .. ARGV[1]
  redis.call('ZADD', KEYS[2], id, event)
  redis.call('ZREMRANGEBYRANK', KEYS[2], 0, -(tonumber(ARGV[2]) + 1))
  redis.call('EXPIRE', KEYS[2], ARGV[3])
  redis.call('PUBLISH', ARGV[4], event)
  return id
  """

  @since """
  local out = {redis.call('GET', KEYS[1]) or '0'}
  for i = 2, #KEYS do
    out[i] = redis.call('ZRANGEBYSCORE', KEYS[i], '(' .. ARGV[1], '+inf', 'LIMIT', 0, ARGV[2])
  end
  return out
  """

  def publish(%__MODULE__{} = r, channel, event, payload, now \\ nil) do
    ts = now || System.system_time(:second)
    "{" <> rest = JSON.encode!(%{"channel" => to_string(channel), "event" => to_string(event), "payload" => payload, "createdAt" => ts})
    args = ["EVAL", @publish, "2", "#{r.prefix}:seq", "#{r.prefix}:ch:#{channel}", rest, r.max_events, r.ttl_seconds, "#{r.prefix}:pubsub:#{channel}", System.system_time(:millisecond)]

    case command(r, args) do
      {:ok, id} when is_integer(id) -> id
      {:error, why} -> raise RuntimeError, "A live event couldn't be published: #{why}"
    end
  end

  def latest_cursor(%__MODULE__{} = r) do
    case command(r, ["GET", "#{r.prefix}:seq"]) do
      {:ok, s} when is_binary(s) -> String.to_integer(s)
      _ -> 0
    end
  end

  def since(%__MODULE__{} = r, channels, after_id \\ 0, limit \\ 50) do
    lim = min(200, max(1, trunc(limit)))
    keys = ["#{r.prefix}:seq" | Enum.map(channels, &"#{r.prefix}:ch:#{&1}")]

    case command(r, ["EVAL", @since, length(keys) | keys] ++ [after_id, lim]) do
      {:ok, [seq | lists]} ->
        events =
          for list <- lists, raw <- list, {:ok, %{"id" => _} = ev} <- [JSON.decode(raw)] do
            ev
          end

        events |> Enum.sort_by(& &1["id"]) |> Lyn.Live.page(String.to_integer(seq), after_id, lim)

      _ ->
        %{"cursor" => after_id, "events" => []}
    end
  end

  @doc "The newest event of each channel after `after_id`, up to the number `latest`."
  def newest_of_each(%__MODULE__{} = r, channels, after_id, latest) do
    asked = for channel <- channels, do: ["ZREVRANGEBYSCORE", "#{r.prefix}:ch:#{channel}", latest, "(#{after_id}", "LIMIT", 0, 1]

    case Redis.pipeline(r.url, asked, timeout: r.timeout) do
      {:ok, replies} -> for {:ok, [raw | _]} <- replies, {:ok, %{"id" => _} = event} <- [JSON.decode(raw)], do: event
      _ -> []
    end
  end

  @max_channels 1000
  @scores """
  local out = {}
  for i = 1, #KEYS do
    local found = redis.call('ZREVRANGE', KEYS[i], 0, ARGV[1] - 1, 'WITHSCORES')
    local scores = {}
    for j = 2, #found, 2 do scores[#scores + 1] = found[j] end
    out[i] = scores
  end
  return out
  """

  @doc "For Lyn Studio: the `limit` newest events of all channels, as `{channel, text}`, and the channels, latest event first."
  def newest(%__MODULE__{} = r, limit) do
    with {:ok, keys} <- channel_keys(r, "0", MapSet.new()),
         {:ok, scores} <- if(keys == [], do: {:ok, []}, else: command(r, ["EVAL", @scores, length(keys) | keys] ++ [limit])) do
      found = for {key, list} <- Enum.zip(keys, scores), score <- list, do: {score |> Float.parse() |> elem(0) |> trunc(), key}
      found = Enum.sort(found, :desc)
      name = &String.replace_prefix(&1, "#{r.prefix}:ch:", "")

      with {:ok, events} <- events(r, Enum.take(found, limit)) do
        {:ok, for({{_, key}, text} <- events, do: {name.(key), text}), found |> Enum.map(&name.(elem(&1, 1))) |> Enum.uniq()}
      end
    end
  end

  defp events(_r, []), do: {:ok, []}

  defp events(r, wanted) do
    with {:ok, replies} <- Redis.pipeline(r.url, for({score, key} <- wanted, do: ["ZRANGEBYSCORE", key, score, score]), timeout: r.timeout) do
      # (one that went in the meantime isn't there)
      {:ok, for({one, {:ok, [text | _]}} <- Enum.zip(wanted, replies), do: {one, text})}
    end
  end

  # (SCAN: `KEYS` would hold up everybody else)
  defp channel_keys(r, cursor, found) do
    pattern = String.replace("#{r.prefix}:ch:", ~r/[\\*?\[\]]/, "\\\\\\0") <> "*"

    with {:ok, [next, keys]} <- command(r, ["SCAN", cursor, "MATCH", pattern, "COUNT", "500"]) do
      found = Enum.into(keys, found)

      cond do
        MapSet.size(found) > @max_channels -> {:error, "More than #{@max_channels} channels: too many to list"}
        next == "0" -> {:ok, Enum.sort(found)}
        true -> channel_keys(r, next, found)
      end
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
    seq = take_number(m.hub_url)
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
        change_ring(m.hub_url, fn ring -> {seq, Enum.map(ring, &if(&1["id"] == seq, do: ev, else: &1))} end)

      {:ok, %{status: s}} ->
        give_up(m.hub_url, seq)
        raise RuntimeError, "Mercure publish failed with HTTP #{s}"

      {:error, r} ->
        give_up(m.hub_url, seq)
        raise RuntimeError, "Mercure publish error: #{inspect(r)}"
    end
  end

  # The newest events, for pages that ask. One that the hub hasn't got yet is there with its number only (`"since"`): pages
  # hear of nothing after it before it is decided, or they would never ask for it. For a minute at most
  @keep 250
  @undecided 60_000

  # Never below the clock's milliseconds: after a restart, pages that are open go on from the last number they saw
  defp take_number(url) do
    change_ring(url, fn ring ->
      now = System.system_time(:millisecond)
      number = Enum.max([now | Enum.map(ring, &(&1["id"] + 1))])
      {number, Enum.take(ring ++ [%{"id" => number, "since" => now}], -@keep)}
    end)
  end

  defp give_up(url, number), do: change_ring(url, fn ring -> {:ok, Enum.reject(ring, &(&1["id"] == number))} end)

  defp change_ring(url, fun) do
    :global.trans({{__MODULE__, url}, self()}, fn ->
      {result, ring} = :mercure_ring |> State.get_global(url, []) |> fun.()
      State.put_global(:mercure_ring, url, ring)
      result
    end, [node()])
  end

  defp decided(url) do
    now = System.system_time(:millisecond)

    :mercure_ring
    |> State.get_global(url, [])
    |> Enum.reject(&(is_map_key(&1, "since") and now - &1["since"] > @undecided))
    |> Enum.take_while(&(not is_map_key(&1, "since")))
  end

  @doc "For Lyn Studio: the events kept here, the newest first."
  def newest(%__MODULE__{hub_url: url}), do: url |> decided() |> Enum.reverse()

  def latest_cursor(%__MODULE__{hub_url: url}) do
    case decided(url) do
      [] -> 0
      list -> list |> List.last() |> Map.get("id", 0)
    end
  end

  def since(%__MODULE__{hub_url: url}, channels, after_id \\ 0, limit \\ 50) do
    events = decided(url)
    latest = with(%{"id" => id} <- List.last(events), do: id, else: (_ -> 0))

    events
    |> Enum.filter(&(&1["id"] > after_id and &1["channel"] in channels))
    |> Lyn.Live.page(latest, after_id, min(200, max(1, trunc(limit))))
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
  require Logger

  @ns :live
  @path "/_lyn/live"
  @events_table "_lyn_live_events"
  @default_retention 3600

  def path, do: @path
  def events_table, do: @events_table

  @doc """
  Keeps the events in another database than the default one: `Lyn.Live.use_connection("events")`. Pages look there, whichever
  connection a write was on.
  """
  def use_connection(name), do: State.put_global(@ns, :connection, to_string(name))

  @doc "The name of the database connection that events are kept in."
  def connection, do: State.get_global(@ns, :connection, "default")

  # (looked for first: making what is there takes locks, and rights that the app's database user may not have)
  def ensure_table(connection \\ nil) do
    connection = connection || connection()
    if Schema.has_table?(@events_table, connection), do: :ok, else: create_table(connection)
  end

  defp create_table(connection) do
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
      not name?(ch) ->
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

  defp name?(ch), do: ch != "" and byte_size(ch) <= 191 and not Regex.match?(~r/[\x00-\x1F\x7F]/, ch)

  @doc "Whether the app has a channel of this name, or a pattern for it, that a page may follow (when its guard lets it)."
  def registered?(ch) when is_binary(ch), do: name?(ch) and has_channel_matching?(ch)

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

        Enum.each(channels, &publish_for_write(&1, safe_payload, action, connection))
        :ok
    end
  end

  # The event of a write (or of a job) on `written_on`. It goes to where pages look, whichever connection that is: in the same
  # transaction when that is the same one, otherwise when the write is there to be read. The write has happened, so this never
  # fails it
  @doc false
  def publish_for_write(channel, payload, event, written_on) do
    kept_in = connection()

    if external_transport?() or to_string(written_on) != kept_in do
      quietly(channel, fn ->
        Db.after_commit(fn -> quietly(channel, fn -> Db.after_end(fn -> quietly(channel, fn -> publish(channel, payload, event) end) end, kept_in) end) end, written_on)
      end)
    else
      quietly(channel, fn -> publish(channel, payload, event) end)
    end

    :ok
  end

  defp quietly(channel, fun) do
    fun.()
    :ok
  rescue
    e -> Logger.warning("[lyn] Live: publishing to '#{channel}' failed; the write itself went through. #{Lyn.Dev.Mask.reason(e)}")
  catch
    kind, reason -> Logger.warning("[lyn] Live: publishing to '#{channel}' failed; the write itself went through. #{Lyn.Dev.Mask.reason(kind, reason)}")
  end

  @doc """
  Sends an event to a channel, and gives its number. In a transaction of the database that events are kept in it belongs to
  that: pages hear of it after the `COMMIT`, and never when it is rolled back. Redis and Mercure send it at once.
  """
  def publish(channel, payload \\ nil, event \\ "change", connection \\ nil, now \\ nil) do
    ts = now || System.system_time(:second)
    connection = to_string(connection || connection())
    id = publish_to(State.get_global(@ns, :transport), channel, payload, event, connection, ts)
    if Db.in_transaction?(connection), do: Db.after_commit(&Lyn.Live.Push.wake/0, connection), else: Lyn.Live.Push.wake()
    id
  end

  defp publish_to(transport, channel, payload, event, connection, ts) do
    case transport do
      %RedisTransport{} = r ->
        RedisTransport.publish(r, channel, event, payload, ts)

      %MercureTransport{} = m ->
        MercureTransport.publish(m, channel, event, payload, ts)

      nil ->
        ensure_table(connection)
        id = store(connection, [to_string(channel), to_string(event), if(is_nil(payload), do: nil, else: JSON.encode!(payload)), ts])
        Db.after_commit(fn -> maybe_auto_prune(connection, ts) end, connection)
        Db.after_commit(fn -> notify_hub_if_configured(id, channel, event, payload) end, connection)
        id
    end
  end

  # The next number, or the clock's milliseconds when those are higher: a new database file begins at 1 again, and pages that
  # are open would take its events for ones they have seen
  defp store(connection, values) do
    if Db.driver(connection) == "sqlite" do
      Db.insert(
        "INSERT INTO \"#{@events_table}\" (id, channel, event, payload, created_at)" <>
          " VALUES (MAX(?, 1 + COALESCE((SELECT seq FROM sqlite_sequence WHERE name = '#{@events_table}'), 0)), ?, ?, ?, ?)",
        [System.system_time(:millisecond) | values],
        connection
      )
    else
      Db.table(@events_table, connection) |> Query.insert_get_id(Map.new(Enum.zip(~w(channel event payload created_at), values)))
    end
    |> String.to_integer()
  end

  @doc """
  The number of the newest event, for a page that has live values: taken once for each page, before the first component with one
  of its own runs, so that a change while the values are read is not missed. A page whose events can't be read is shown all the same.
  """
  def page_cursor do
    with nil <- State.pget(:lyn_live_cursor) do
      cursor =
        try do
          latest_cursor()
        rescue
          e ->
            Logger.warning("[lyn] Live: the events can't be read. #{Lyn.Dev.Mask.reason(e)}")
            0
        end

      State.pput(:lyn_live_cursor, cursor)
    end
  end

  def latest_cursor(connection \\ nil) do
    connection = connection || connection()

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

  def since(channels, after_id \\ 0, limit \\ 50, connection \\ nil) when is_list(channels) do
    connection = connection || connection()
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
          latest = latest_cursor(connection)

          rows =
            Db.table(@events_table, connection)
            |> Query.where_in("channel", channels)
            |> Query.where("id", ">", after_id)
            |> Query.order_by("id", "ASC")
            |> Query.limit(lim)
            |> Query.get()

          rows |> Enum.map(&from_row/1) |> page(latest, after_id, lim)
        end
    end
  end

  defp from_row(row) do
    %{
      "id" => row["id"],
      "channel" => row["channel"],
      "event" => row["event"],
      "payload" => row["payload"] && (case JSON.decode(row["payload"]) do {:ok, v} -> v; _ -> row["payload"] end),
      "createdAt" => row["created_at"]
    }
  end

  @doc """
  The newest event of each channel after `after_id`, as `since/4` gives them: for somebody who missed too many to get all of
  them. The cursor is the number of the newest event of all.
  """
  def newest_of_each(channels, after_id) do
    latest = max(latest_cursor(), after_id)

    events =
      case State.get_global(@ns, :transport) do
        %RedisTransport{} = redis ->
          RedisTransport.newest_of_each(redis, channels, after_id, latest)

        # (it keeps 250 events in all)
        %MercureTransport{} = mercure ->
          MercureTransport.since(mercure, channels, after_id, 200)["events"]

        nil ->
          for channel <- channels,
              row <- Db.select("SELECT * FROM \"#{@events_table}\" WHERE channel = ? AND id > ? AND id <= ? ORDER BY id DESC LIMIT 1", [channel, after_id, latest], connection()),
              do: from_row(row)
      end

    %{"cursor" => latest, "events" => Enum.sort_by(events, & &1["id"])}
  end

  # --- For Lyn Studio ---------------------------------------------------------------------------------------------------

  @doc """
  The channels and the newest events that the transport keeps, for Lyn Studio. Nothing is made or changed by it:
  `%{"transport", "scope", "error", "channels" => [%{"name", "pattern", "subscribers"}], "events"}`.
  `subscribers` are the answers that this server keeps open.
  """
  def overview(opts \\ []) do
    max_events = Keyword.get(opts, :events, 50)
    max_channels = Keyword.get(opts, :channels, 200)
    {transport, scope, found} = newest(State.get_global(@ns, :transport), max_events)
    {events, seen, error} = with {:error, why} <- found, do: {nil, [], why}
    streams = Lyn.Live.Push.channels()
    own = State.get_global(@ns, :channels, []) |> Enum.uniq_by(& &1.pattern)
    names = Enum.map(own, & &1.pattern)
    others = for name <- Enum.uniq(seen ++ (streams |> List.flatten() |> Enum.sort())), name not in names, do: %{pattern: name, regex: nil}

    channels =
      for %{pattern: name, regex: regex} <- Enum.take(own ++ others, max_channels) do
        follows? = fn channel -> channel == name or (regex != nil and Regex.match?(regex, channel)) end
        %{"name" => name, "pattern" => pattern?(name), "subscribers" => Enum.count(streams, fn channels -> Enum.any?(channels, follows?) end)}
      end

    %{"transport" => transport, "scope" => scope, "error" => error, "channels" => channels, "events" => events}
  end

  @doc "Whether a name stands for many channels: `orders:{id}`, `orders:*`."
  def pattern?(name), do: name =~ ~r/\*|\{[A-Za-z_][A-Za-z0-9_]*\}/

  # {transport, scope, {events, channels, nil} | {:error, why}}
  defp newest(nil, limit) do
    {"database", "shared",
     cond do
       not Db.has_connection?(connection()) ->
         {:error, "Events are kept in the database, and none is connected"}

       Db.not_made_yet?(connection()) or not Schema.has_table?(@events_table, connection()) ->
         {[], [], nil}

       true ->
         # (a payload may be long: no more of it is read than is shown)
         rows = Db.select("SELECT id, channel, event, substr(payload, 1, 8200) AS payload, created_at FROM \"#{@events_table}\" ORDER BY id DESC LIMIT ?", [limit], connection())

         channels =
           Db.select("SELECT channel, MAX(id) AS last FROM (SELECT id, channel FROM \"#{@events_table}\" ORDER BY id DESC LIMIT 1000) GROUP BY channel ORDER BY last DESC", [], connection())

         {for(row <- rows, do: shown(row["id"], row["channel"], row["event"], row["payload"] || "null", row["created_at"])), Enum.map(channels, & &1["channel"]), nil}
     end}
  rescue
    e -> {"database", "shared", {:error, Exception.message(e)}}
  end

  defp newest(%RedisTransport{} = redis, limit) do
    {"redis", "shared",
     with {:ok, events, channels} <- RedisTransport.newest(redis, limit) do
       events =
         for {channel, text} <- events, {:object, fields} <- [ordered(text)] do
           field = fn name -> with({_, value} <- List.keyfind(fields, name, 0), do: value) end
           shown(field.("id"), channel, field.("event"), written(field.("payload")), field.("createdAt"))
         end

       {events, channels, nil}
     end}
  end

  defp newest(%MercureTransport{} = mercure, limit) do
    ring = MercureTransport.newest(mercure)
    events = for event <- Enum.take(ring, limit), do: shown(event["id"], event["channel"], event["event"], JSON.encode!(event["payload"]), event["createdAt"])
    {"mercure", "process", {events, ring |> Enum.map(& &1["channel"]) |> Enum.uniq(), nil}}
  end

  defp shown(id, channel, event, payload, at) do
    {payload, _} = Lyn.Dev.Mask.start(payload, 8192)
    %{"id" => id, "channel" => channel, "event" => event, "payload" => payload, "createdAt" => at}
  end

  # JSON whose objects keep their order (`{:object, [{name, value}]}`), and back to its text
  defp ordered(text) do
    case JSON.decode(text, nil, object_start: fn _ -> [] end, object_push: fn key, value, acc -> [{key, value} | acc] end, object_finish: fn acc, old -> {{:object, Enum.reverse(acc)}, old} end) do
      {value, _, _} -> value
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp written(value), do: value |> written_parts() |> IO.iodata_to_binary()
  defp written_parts({:object, fields}), do: [?{, fields |> Enum.map(fn {key, value} -> [JSON.encode!(key), ?:, written_parts(value)] end) |> Enum.intersperse(?,), ?}]
  defp written_parts(list) when is_list(list), do: [?[, list |> Enum.map(&written_parts/1) |> Enum.intersperse(?,), ?]]
  defp written_parts(value), do: JSON.encode!(value)

  # `latest` was read before the events: what comes between the two is for the next time. And when there are more events
  # than were asked for, the next page starts after the last one of this.
  @doc false
  def page(events, latest, after_id, limit) do
    page = Enum.take(events, limit)
    last = if page == [], do: after_id, else: List.last(page)["id"]
    %{"cursor" => if(length(page) == limit, do: last, else: Enum.max([latest, last, after_id])), "events" => page}
  end

  @doc """
  How live data is pushed to browsers. `push(false)` makes them ask instead, for a proxy that holds answers back.

    * `per_browser: 1`, `per_address: 50`, `total: 1000` - how many answers may be open at once. Others keep asking
    * `idle: 600`, `max_age: 3600` - the seconds after which one without news, or any, ends. The browser comes back
    * `check: 15` - the seconds after which the guards are asked again when nothing happens
    * `every: 1.0` - the seconds between two looks at what other processes published
  """
  def push(options), do: Lyn.Live.Push.configure(options)

  def prune(older_than_seconds \\ @default_retention, connection \\ nil, now \\ nil) do
    connection = connection || connection()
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
    Lyn.Live.Push.reset()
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
  rescue
    # (the event is stored: old ones that stay are nobody's concern)
    e -> Logger.warning("[lyn] Live: removing old events failed. #{Lyn.Dev.Mask.reason(e)}")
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
