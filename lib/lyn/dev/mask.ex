defmodule Lyn.Dev.Mask do
  @moduledoc """
  The one place that takes secrets out of the messages that Lyn Studio and the Admin Console show or keep: the errors of a
  driver or a mail server can repeat the address they were given, password included. (What the profiler keeps of a request
  goes through `Lyn.Dev.Redact`, by the names of its fields and columns.)

  A text of any size and origin goes in: only its start is ever looked at.
  """

  alias Lyn.Config.Env
  alias Lyn.Dev.Redact
  alias Lyn.Mail.Mailer
  alias Lyn.State

  @message_chars 1000
  # More of a message than this isn't even looked at
  @message_bytes 65_536
  @min_secret 4

  @doc "What `secrets/1` leaves of a message, at most 1,000 characters of it."
  def message(text) do
    {start, _} = start(text, @message_bytes)
    start |> secrets() |> cut(@message_chars)
  end

  @doc "The message of something that failed, for Studio: an exception, a text or any other term."
  def reason(text) when is_binary(text) and text != "", do: message(text)
  def reason(e) when is_exception(e), do: e |> Exception.message() |> message()
  # (a term of many megabytes isn't written out whole)
  def reason(term), do: term |> inspect(limit: 50, printable_limit: 1000) |> message()

  @doc "...with what kind of end it was before it: `** (exit) :killed`."
  def reason(:error, e) when is_exception(e), do: reason(e)
  def reason(kind, reason), do: cut("** (#{kind}) " <> (reason |> without_arguments() |> reason()), @message_chars)

  @doc "What a process ended with, without the arguments of the call it failed in: `{:noproc, {GenServer, :call, 3}}`."
  def without_arguments({why, {module, name, arguments}}) when is_atom(module) and is_atom(name) and is_list(arguments), do: {without_arguments(why), {module, name, length(arguments)}}
  def without_arguments({why, [entry | _] = stack}) when is_tuple(entry) and tuple_size(entry) in 3..4, do: {why, stack(stack)}
  def without_arguments(why), do: why

  @doc """
  The stack of something that failed, for a log: a stack holds the arguments of the call that failed, and a password may be
  among them. How many there were is enough.
  """
  def stack(stack) do
    Enum.map(stack, fn
      {module, name, arguments, info} when is_list(arguments) -> {module, name, length(arguments), Keyword.delete(info, :error_info)}
      {fun, arguments, info} when is_list(arguments) -> {fun, length(arguments), info}
      other -> other
    end)
  end

  @doc """
  The text without the values of secret settings, the user and password of an address (also of one that can't be parsed, or
  has no scheme), the values of secret names in a query (`?token=`), and those of `password=` and the like.
  """
  def secrets(text) when is_binary(text) do
    text = text |> String.replace_invalid() |> Redact.forget(known()) |> addresses() |> Redact.queries()

    Regex.replace(
      ~r/\b(password|passwd|pwd)("?\s*=>?\s*|"?\s*[,:]\s*(?="))("[^"]*"?|'[^']*'?|[^\s;,&)}\]]+)/i,
      text,
      fn _, name, between, _ -> name <> between <> Redact.mask() end
    )
  end

  # The secrets of this app: those of .env by their names, and those its code gave to Lyn
  defp known do
    from_env = for {name, value} <- Env.loaded_values(), secret_name?(name), not path?(value), do: value
    transport = with %{} = transport <- State.get_global(:live, :transport), do: transport |> Map.take([:publisher_key, :subscriber_key, :hub_secret]) |> Map.values()
    hub = with %{secret: secret} <- State.get_global(:live, :hub), do: [secret]
    disks = for {{:disk, _}, %{secret_key: key}} <- State.list_global(:storage), do: key
    oauth = for {{:cfg, _}, config} <- State.list_global(:oauth), do: config[:client_secret] || config["client_secret"]

    [from_env, transport, hub, disks, oauth, State.get_global(:auth, :secret), State.get_global(:oauth, :state_secret), State.get_global(:service_auth, :ed25519_priv), Mailer.secrets()]
    |> List.flatten()
    |> Enum.filter(&(is_binary(&1) and byte_size(&1) >= @min_secret))
    |> Enum.uniq()
  end

  # (PWD is the shell's folder and SSH_AUTH_SOCK a socket, not a password: every message with a file's name in it would lose it)
  defp secret_name?(name) when name in ["PWD", "OLDPWD", "SSH_AUTH_SOCK"], do: false
  defp secret_name?(name), do: Redact.sensitive?(name) or Regex.match?(~r/(?:\A|_)(?:KEY|SALT|PASS|PW|AUTH|PRIVATE|SIGNATURE)(?:_|\z)/i, name)

  # The place of a key, not the key: SERVICE_ACCOUNT_KEY=/run/secrets/service.json
  defp path?("/" <> _ = value), do: :binary.match(value, <<0>>) == :nomatch and File.exists?(value)
  defp path?(_), do: false

  # From the start of the user to the last `@` of a word: S3cr/et@1 is a password that somebody has.
  # (By hand: a pattern would try every `:` of a long word against every `@`.)
  defp addresses(text) do
    if :binary.match(text, "@") == :nomatch, do: text, else: ~r/\s+/u |> Regex.split(text, include_captures: true) |> Enum.map_join(&address/1)
  end

  @doc """
  Masks only addresses with a scheme, a user and a password: for texts that aren't messages, such as headers and pages, where
  `mailto:ann@x.example` and `https://x.example/@ann` stay.
  """
  def urls(text) do
    if :binary.match(text, "://") != :nomatch and :binary.match(text, "@") != :nomatch,
      do: ~r/[\s"'<>]+/ |> Regex.split(text, include_captures: true) |> Enum.map_join(&url/1),
      else: text
  end

  defp url(word) do
    with {scheme, 3} <- :binary.match(word, "://"),
         [_ | _] = ats <- :binary.matches(word, "@"),
         {at, 1} = List.last(ats),
         true <- at > scheme + 3 and :binary.match(word, ":", scope: {scheme + 3, at - scheme - 3}) != :nomatch do
      binary_part(word, 0, scheme + 3) <> Redact.mask() <> binary_part(word, at, byte_size(word) - at)
    else
      _ -> word
    end
  end

  defp address(word) do
    with [{first, 1} | _] = ats <- :binary.matches(word, "@"),
         {last, 1} = List.last(ats),
         before = binary_part(word, 0, last),
         at when is_integer(at) <- user_start(before, first) do
      binary_part(before, 0, at) <> Redact.mask() <> binary_part(word, last, byte_size(word) - last)
    else
      _ -> word
    end
  end

  # Where the user and password start: after `scheme://`, or after what can't be a user's name before the first `:`
  defp user_start(before, first_at) do
    scheme = with [{at, length}] <- Regex.run(~r{[a-z][a-z0-9+.-]*://}i, before, return: :index), do: {at, at + length}

    case {scheme, plain_colon(before, 0)} do
      {nil, nil} -> nil
      {nil, at} -> name_start(before, at)
      # (`a:b@one,redis://c:d@two`: both)
      {{from, _}, at} when is_integer(at) and at < from and first_at < from -> name_start(before, at)
      {{_, to}, _} -> to
    end
  end

  # The first `:` with something after it: not `::`, and not those of {"id":7,"to":"ann@x.example"}
  defp plain_colon(text, from) when from >= byte_size(text), do: nil

  defp plain_colon(text, from) do
    case :binary.match(text, ":", scope: {from, byte_size(text) - from}) do
      :nomatch ->
        nil

      {at, 1} when at + 1 == byte_size(text) ->
        nil

      {at, 1} ->
        quoted? = at > 0 and :binary.at(text, at - 1) == ?"
        next = :binary.at(text, at + 1)

        cond do
          next == ?: -> plain_colon(text, at + 2)
          not quoted? -> at
          next in [?", ?{, ?[] -> plain_colon(text, at + 1)
          json_value?(binary_part(text, at + 1, min(40, byte_size(text) - at - 1))) -> plain_colon(text, at + 1)
          true -> at
        end
    end
  end

  defp json_value?(text), do: Regex.match?(~r/\A(?:-?[0-9][0-9.eE+-]*|true|false|null)[,}\]]/, text)

  defp name_start(text, at) do
    case :binary.matches(binary_part(text, 0, at), ~w(" ' ` \( < [ { = , ; :)) do
      [] -> 0
      found -> found |> List.last() |> then(fn {from, length} -> from + length end)
    end
  end

  @doc """
  The start of a text: valid UTF-8, at most this many bytes of it, then `…` when there was more (`true`). The rest is never
  looked at, so a mail of many megabytes costs no more than what is kept of it.
  """
  def start(text, limit) do
    text = if is_binary(text), do: text, else: IO.iodata_to_binary(text)
    # (a character that is cut off there is behind the limit)
    head = text |> binary_part(0, min(byte_size(text), limit + 4)) |> :binary.copy() |> String.replace_invalid()
    if byte_size(text) > limit or byte_size(head) > limit, do: {Redact.cut(head, limit) <> "…", true}, else: {head, false}
  end

  @doc "At most this many characters of a text, then `…` when there was more."
  def cut(text, chars) when byte_size(text) <= chars, do: text
  def cut(text, chars), do: cut(text, chars, 0)

  defp cut(text, _, bytes) when bytes >= byte_size(text), do: text
  defp cut(text, 0, bytes), do: binary_part(text, 0, bytes) <> "…"

  defp cut(text, left, bytes) do
    length =
      case :binary.at(text, bytes) do
        lead when lead < 0xC0 -> 1
        lead when lead < 0xE0 -> 2
        lead when lead < 0xF0 -> 3
        _ -> 4
      end

    cut(text, left - 1, bytes + length)
  end
end
