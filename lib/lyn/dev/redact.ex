defmodule Lyn.Dev.Redact do
  @moduledoc """
  Takes secrets out of what the profiler keeps for Studio.

  A value is a secret when its name says so (`password`, `apiKey`, `reset_token`, `authorization` ...): the name of a
  field, of a server function's argument, of the column that an SQL binding goes to. Text that can't be parsed (JSON that
  is cut off, a form, a page) is searched for such names. A secret found in one place is also taken out wherever else the
  request repeats it: its address, a header, an SQL statement, an error message.
  """

  alias Lyn.Dev.{Mask, SqlColumns}
  alias Lyn.Http.SafeJson
  alias Lyn.Runtime.Html

  @mask "••••••••"
  @headers ~w(cookie set-cookie authorization x-csrf-token x-api-key proxy-authorization)
  # Parts of names, compared without capitals, `_` and `-`
  @names ~w(password passwd pwd passphrase secret token apikey privatekey credential authorization creditcard cardnumber cvv)
  # A `=` in an address that is written in another one
  @encoded_sign ~r/%(?:25)*3d/i
  @max_depth 6
  @max_entries 100
  @max_text 1024
  @max_statement 100_000
  # A shorter secret is part of any text, so it is masked in its own place only
  @min_secret 4

  def mask, do: @mask

  @doc "Whether a value with this name is a secret."
  def sensitive?(name) do
    name = to_text(name)
    letters = for <<c <- String.downcase(name)>>, c in ?a..?z or c in ?0..?9, into: "", do: <<c>>
    # (not `className`)
    Enum.any?(@names, &String.contains?(letters, &1)) or Regex.match?(~r/(?<![A-Za-z])ssn(?![a-z])/i, name)
  end

  # --- What the secrets are ---------------------------------------------------------------------------------------------

  @doc "The values under such names in `term`. With `secret?`, `term` has such a name itself."
  def secrets(term, secret? \\ false), do: term |> collect(secret?, 0, []) |> Enum.uniq()

  defp collect(_, _, depth, found) when depth > @max_depth, do: found

  defp collect(map, secret?, depth, found) when is_map(map) and not is_struct(map) do
    Enum.reduce(map, found, fn {name, value}, found -> collect(value, secret? or sensitive?(name), depth + 1, found) end)
  end

  defp collect(list, secret?, depth, found) when is_list(list) do
    if List.improper?(list), do: found, else: Enum.reduce(list, found, &collect(&1, secret?, depth + 1, &2))
  end

  defp collect(text, true, _, found) when is_binary(text) and text != "", do: [text | found]
  defp collect(number, true, _, found) when is_number(number), do: if(byte_size(to_string(number)) >= @min_secret, do: [to_string(number) | found], else: found)
  defp collect(_, _, _, found), do: found

  # --- Values -----------------------------------------------------------------------------------------------------------

  @doc "A value small enough to keep, with every secret masked."
  def value(term, secrets \\ []), do: value(term, secrets, 0)

  defp value(_, _, depth) when depth > @max_depth, do: "…"
  defp value(nil, _, _), do: nil
  defp value(flag, _, _) when is_boolean(flag), do: flag
  defp value(%Lyn.Db.Model{} = record, secrets, depth), do: record |> Lyn.Db.Model.to_map() |> value(secrets, depth)

  defp value(map, secrets, depth) when is_map(map) and not is_struct(map) do
    kept = Map.new(Enum.take(map, @max_entries), fn {name, value} -> {to_text(name), if(sensitive?(name), do: @mask, else: value(value, secrets, depth + 1))} end)
    if map_size(map) > @max_entries, do: Map.put(kept, "…", "(#{map_size(map) - @max_entries} more)"), else: kept
  end

  defp value(list, secrets, depth) when is_list(list) do
    if List.improper?(list) do
      list |> inspect(limit: 20) |> value(secrets, depth)
    else
      kept = list |> Enum.take(@max_entries) |> Enum.map(&value(&1, secrets, depth + 1))
      more = length(list) - @max_entries
      if more > 0, do: kept ++ ["(#{more} more)"], else: kept
    end
  end

  defp value(text, secrets, _) when is_binary(text) do
    if String.valid?(text) do
      text = text |> forget(secrets) |> Mask.urls() |> queries()
      if byte_size(text) > @max_text, do: cut(text, @max_text) <> "…", else: text
    else
      size(text)
    end
  end

  defp value(number, secrets, _) when is_number(number), do: if(to_string(number) in secrets, do: @mask, else: number)
  defp value(atom, _, _) when is_atom(atom), do: Atom.to_string(atom)
  defp value({:blob, bytes}, _, _) when is_binary(bytes), do: size(bytes)
  defp value({:blob_size, bytes}, _, _), do: "(#{bytes} bytes)"
  defp value(other, secrets, depth), do: other |> inspect(limit: 20, printable_limit: 200) |> value(secrets, depth)

  def size(bytes), do: "(#{byte_size(bytes)} bytes)"

  @doc "Headers: those that sign somebody in, and any whose name says it is a secret. The others are searched as text."
  def headers(headers, secrets) do
    Map.new(headers, fn {name, value} ->
      name = to_text(name)
      secret? = String.downcase(name) in @headers or sensitive?(name)
      {name, if(secret?, do: @mask, else: value |> to_text() |> text(secrets))}
    end)
  end

  # --- Text -------------------------------------------------------------------------------------------------------------

  @doc """
  Masks the values of such names in text that isn't parsed: JSON that is cut off or broken, a form or the query of an
  address, the parts of a multipart body, the fields of a page; and tokens and password hashes anywhere.
  """
  def text(text, secrets) do
    text
    |> forget(secrets)
    # redis://app:secret@host, in a message, a page or a header
    |> Mask.urls()
    |> queries()
    # "password": "abc, the end may be missing
    |> mask_named(~r/("((?:[^"\\]|\\.)*+)"\s*:\s*)(?:"(?:[^"\\]|\\.)*+"?|[^\s,}\]"\[{]+)/s)
    |> mask_open_list()
    |> mask_named(~r/((?:\A|[?&;\s])([^=&?;\s"<>]{1,200})=)[^&;\s"<>]+/)
    |> mask_named(~r/(\bname="([^"]*)"[^\r\n]*(?:\r?\n[^\r\n]+)*\r?\n\r?\n)(?:(?!\r?\n--).)+/s)
    |> mask_named(~r/(\bname="([^"]*)"[^<>]*?\s(?:value|content)=")[^"]+/)
    |> String.replace(~r/\$(?:2[abxy]|argon2id?|lyn-pbkdf2-sha256)\$[^\s"'<>&]+|\beyJ[\w-]+\.[\w-]+(?:\.[\w-]*)?/, @mask)
  end

  @doc """
  Addresses without the values of secret names in their query: `/reset?token=`. In an address in it too, however it is
  encoded: `/login?next=%2Freset%3Ftoken%3Dabc`.
  """
  def queries(text) do
    if :binary.match(text, ["=", "%"]) == :nomatch do
      text
    else
      text =
        Regex.replace(~r/([?&;])([^=&;?#\s"'<>]+)=([^&;#\s"'<>]+)/, text, fn whole, before, name, value ->
          if value != @mask and (name |> decoded() |> sensitive?() or holds_secret?(value)), do: "#{before}#{name}=#{@mask}", else: whole
        end)

      # (a value of a form can be such an address itself)
      if Regex.match?(@encoded_sign, text),
        do: ~r/[\s"'<>=&;]+/ |> Regex.split(text, include_captures: true) |> Enum.map_join(&if(Regex.match?(@encoded_sign, &1) and holds_secret?(&1), do: @mask, else: &1)),
        else: text
    end
  end

  # Whether a value is an address with a secret in its query. More than four times encoded, nobody knows what it says
  defp holds_secret?(value, left \\ 4)
  defp holds_secret?(_, 0), do: true

  defp holds_secret?(value, left) do
    names = Regex.scan(~r/[?&;]([^=&;?#\s]+)=[^&;#\s]/, value, capture: :all_but_first)

    Enum.any?(names, fn [name] -> name |> unescaped() |> sensitive?() end) or
      case unescaped(value) do
        ^value -> false
        plain -> holds_secret?(plain, left - 1)
      end
  end

  defp unescaped(text), do: Regex.replace(~r/%([0-9a-f]{2})/i, text, fn _, hex -> Base.decode16!(hex, case: :mixed) end)

  defp mask_named(text, pattern) do
    Regex.replace(pattern, text, fn whole, before, name -> if name |> decoded() |> sensitive?(), do: before <> @mask, else: whole end)
  end

  # "tokens": [... or "args": [...: where it ends isn't known here, and arguments go by position. All that follows goes
  defp mask_open_list(text) do
    ~r/"((?:[^"\\]|\\.)*+)"\s*:\s*[\[{]/s
    |> Regex.scan(text, return: :index)
    |> Enum.find_value(text, fn [{at, length}, {name_at, name_length}] ->
      name = binary_part(text, name_at, name_length)
      if name == "args" or sensitive?(name), do: binary_part(text, 0, at + length) <> @mask
    end)
  end

  defp decoded(name) do
    URI.decode(name)
  rescue
    _ -> name
  end

  @doc "Takes out values that are masked elsewhere, also as an address, JSON or a page writes them."
  def forget(text, secrets) do
    case for(secret <- secrets, byte_size(secret) >= @min_secret, form <- forms(secret), form != "", uniq: true, do: form) do
      [] -> text
      # (where two begin, the longer one)
      forms -> String.replace(text, Enum.sort_by(forms, &byte_size/1, :desc), @mask)
    end
  end

  defp forms(secret) do
    plain = String.replace_invalid(secret)
    [secret, URI.encode(secret, &URI.char_unreserved?/1), URI.encode_www_form(secret), plain |> SafeJson.encode() |> String.slice(1..-2//1), Html.escape(plain)]
  end

  @doc "The first bytes of a text, without half a character at the end."
  def cut(text, bytes) when byte_size(text) <= bytes, do: text

  def cut(text, bytes) do
    part = binary_part(text, 0, bytes)

    case :unicode.characters_to_binary(part) do
      {:incomplete, whole, _} -> whole
      _ -> part
    end
  end

  # --- SQL --------------------------------------------------------------------------------------------------------------

  @doc """
  The values bound to a statement (`Lyn.Dev.SqlColumns` says what they belong to): masked when they are stored in or compared
  with such a column, repeat a secret of the request, or are the hash of a password; and texts whose column the statement
  doesn't tell (`INSERT INTO users VALUES (?)`).
  """
  def bindings(sql, values, secrets) do
    read = SqlColumns.of_placeholders(sql)

    for {value, n} <- Enum.with_index(values, 1) do
      columns = if read == :unknown, do: [:unknown], else: Map.get(read, n, [:unknown])
      hidden? = Enum.any?(columns, fn column -> if column == :unknown, do: is_binary(value), else: sensitive?(column) end)
      if hidden? or secret?(value, secrets), do: @mask, else: value(value, secrets, 1)
    end
  end

  @doc "A statement without the secrets of its request, at most 100,000 characters of it."
  def statement(sql, secrets) do
    # (of one with a whole file in it, the start: a secret that its end cuts in two is gone before)
    {start, cut?} = Mask.start(sql, 4 * @max_statement + 4096)
    text = start |> forget(secrets) |> Mask.urls()
    kept = String.slice(text, 0, @max_statement)
    if cut? or byte_size(kept) < byte_size(text), do: kept <> "… (cut at 100,000 characters)", else: text
  end

  defp secret?(text, secrets) when is_binary(text), do: text in secrets or Regex.match?(~r/\A\$(?:2[abxy]|argon2id?|lyn-pbkdf2-sha256)\$/, text)
  defp secret?(number, secrets) when is_number(number), do: to_string(number) in secrets
  defp secret?(_, _), do: false

  defp to_text(value) when is_binary(value), do: String.replace_invalid(value)
  defp to_text(value) when is_atom(value) or is_number(value), do: to_string(value)
  defp to_text(value), do: inspect(value, limit: 20)
end
