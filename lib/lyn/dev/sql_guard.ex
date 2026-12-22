defmodule Lyn.Dev.SqlGuard do
  @moduledoc """
  Whether an SQL statement is a single read, for Studio's SQL Runner: any other needs the developer's "Allow write
  queries". These rules are the first of two: `Lyn.Db.read/2` has SQLite itself refuse what writes.

  The rules are lyn-php's, so they also know words that only other databases have.
  """

  @starts ~w(SELECT WITH VALUES EXPLAIN SHOW DESCRIBE DESC)

  @words ~w(INSERT UPDATE DELETE MERGE UPSERT CREATE DROP ALTER TRUNCATE RENAME ATTACH DETACH VACUUM REINDEX ANALYZE ANALYSE
    GRANT REVOKE INTO COPY CALL EXEC EXECUTE DO LOCK UNLOCK SET RESET LOAD HANDLER PREPARE DEALLOCATE LISTEN NOTIFY CHECKPOINT CLUSTER
    BEGIN COMMIT ROLLBACK SAVEPOINT RELEASE OUTFILE DUMPFILE UESCAPE SHUTDOWN KILL DBCC BACKUP RESTORE DENY RECONFIGURE WAITFOR
    WRITETEXT UPDATETEXT BULK)

  @functions """
    LOAD_EXTENSION LOAD_FILE READFILE WRITEFILE EDIT FTS3_TOKENIZER LO_.* LOWRITE LOREAD NEXTVAL SETVAL LASTVAL SET_CONFIG SLEEP
    BENCHMARK XP_.* SP_.* OPENROWSET OPENQUERY OPENDATASOURCE DBLINK.* QUERY_TO_XML.* CURSOR_TO_XML.* TABLE_TO_XML.* SCHEMA_TO_XML.*
    DATABASE_TO_XML.* GET_LOCK RELEASE_LOCK RELEASE_ALL_LOCKS MASTER_.*_WAIT SOURCE_POS_WAIT SYS_EXEC SYS_EVAL
    PG_(?:READ_|LS_|FILE_|SLEEP|ADVISORY_|TRY_ADVISORY_|LOGICAL_|REPLICATION_|CREATE_|DROP_|COPY_|BACKUP_|START_BACKUP|STOP_BACKUP|STAT_RESET|STAT_FILE|WAL_REPLAY_|LOG_|TERMINATE_|CANCEL_|RELOAD_CONF|ROTATE_LOGFILE|SWITCH_WAL|PROMOTE|NOTIFY|EXPORT_SNAPSHOT).*
    """
    |> String.split()
    |> Enum.join("|")

  @table_pragmas ~w(table_info table_xinfo index_list index_info index_xinfo foreign_key_list foreign_key_check integrity_check quick_check)
  @pragmas @table_pragmas ++
             ~w(database_list collation_list compile_options function_list module_list pragma_list table_list user_version schema_version
                application_id page_count page_size freelist_count encoding journal_mode foreign_keys data_version auto_vacuum cache_size
                synchronous busy_timeout query_only)

  @doc "nil for a single statement that only reads. Otherwise why not, in words: \"UPDATE is not for reading\"."
  def problem(sql) when is_binary(sql) do
    cond do
      String.contains?(sql, <<0>>) -> "it contains a NUL byte"
      not String.valid?(sql) -> "it is not UTF-8 text"
      true -> with tokens when is_list(tokens) <- tokens(sql, []), do: tokens |> drop_ends() |> statement_problem()
    end
  end

  defp drop_ends(tokens), do: tokens |> Enum.reverse() |> Enum.drop_while(&(&1 == {:mark, ";"})) |> Enum.reverse()

  defp statement_problem(tokens) do
    first = with [{:word, word} | _] <- tokens, do: String.upcase(word)

    cond do
      {:mark, ";"} in tokens -> "only one statement at a time"
      first == "PRAGMA" -> pragma_problem(tl(tokens))
      first in @starts -> words_problem(tokens, first, true)
      true -> "a read starts with SELECT, WITH, VALUES, EXPLAIN, SHOW, DESCRIBE or PRAGMA"
    end
  end

  defp words_problem([], _first, _start?), do: nil

  defp words_problem([{kind, text} | rest], first, start?) do
    upper = text |> then(&if(kind == :name, do: &1 |> String.slice(1..-2//1) |> String.trim(), else: &1)) |> String.upcase()
    denied = if kind == :word and not start? and (first != "SHOW" or upper == "INTO"), do: denied_word(upper)

    cond do
      denied -> "#{denied} is not for reading"
      kind in [:word, :name] and match?([{:mark, "("} | _], rest) and function?(upper) -> "#{upper}() does more than read the database"
      true -> words_problem(rest, first, false)
    end
  end

  # Servers read 1.0INTO as 1.0 INTO, so a word that starts with digits is checked from each of its characters
  defp denied_word(<<c, _::binary>> = word) when c in ?0..?9 do
    Enum.find_value(0..(byte_size(word) - 1), fn at ->
      part = binary_part(word, at, byte_size(word) - at)
      if part in @words, do: part
    end)
  end

  defp denied_word(word), do: if(word in @words, do: word)

  defp function?(name), do: Regex.match?(~r/\A(?:#{@functions})\z/s, name)

  defp pragma_problem(tokens) do
    # PRAGMA main.table_info(users)
    tokens = with [_, {:mark, "."} | rest] <- tokens, do: rest

    case tokens do
      [{:word, name} | rest] ->
        name = String.downcase(name)

        cond do
          name not in @pragmas -> "PRAGMA #{name} is not one of those that only read"
          rest == [] -> nil
          name in @table_pragmas and match?([{:mark, "("}, {kind, _}, {:mark, ")"}] when kind != :mark, rest) -> nil
          true -> "PRAGMA #{name} would set a value"
        end

      _ ->
        "PRAGMA needs the name of a setting"
    end
  end

  # --- The statement in parts -------------------------------------------------------------------------------------------

  defp tokens("", found), do: Enum.reverse(found)
  defp tokens(<<c, rest::binary>>, found) when c in ~c" \t\n\r\f\v", do: tokens(rest, found)

  defp tokens("--" <> rest, found) do
    {line, rest} =
      case String.split(rest, "\n", parts: 2) do
        [line, rest] -> {line, rest}
        [line] -> {line, ""}
      end

    # (where a line ends is another place for some databases)
    if line |> String.trim_trailing("\r") |> String.contains?("\r"), do: "a comment contains a carriage return", else: tokens(rest, found)
  end

  defp tokens("/*" <> rest, found) do
    with [comment, rest] <- String.split(rest, "*/", parts: 2),
         false <- String.contains?(comment, "/*") or String.starts_with?(comment, ["!", "+", "M!"]) do
      tokens(rest, found)
    else
      _ -> "a comment is nested, not closed, or one that the server runs (/*! */)"
    end
  end

  defp tokens(<<quote, _::binary>> = sql, found) when quote in ~c"'\"`[" do
    # A doubled quote stays inside, other than ]]
    pattern =
      case quote do
        ?' -> ~r/\A'(?:[^']|'')*+'/s
        ?" -> ~r/\A"(?:[^"]|"")*+"/s
        ?` -> ~r/\A`(?:[^`]|``)*+`/s
        ?[ -> ~r/\A\[[^\]]*\]/s
      end

    case Regex.run(pattern, sql) do
      [text] -> tokens(after_text(sql, text), [{if(quote == ?', do: :string, else: :name), text} | found])
      nil -> "a quote is not closed"
    end
  end

  defp tokens(sql, found) do
    case Regex.run(~r/\A[^\x00-\x2f\x3a-\x40\x5b-\x5e\x60\x7b-\x7f][^\x00-\x23\x25-\x2f\x3a-\x40\x5b-\x5e\x60\x7b-\x7f]*+/u, sql) do
      [word] ->
        if Regex.match?(~r/[\p{Z}\x{85}]/u, word),
          do: "it has a space outside quotes that is not an ordinary one",
          else: tokens(after_text(sql, word), [{:word, word} | found])

      nil ->
        <<mark::utf8, rest::binary>> = sql
        tokens(rest, [{:mark, <<mark::utf8>>} | found])
    end
  end

  defp after_text(sql, text), do: binary_part(sql, byte_size(text), byte_size(sql) - byte_size(text))
end
