defmodule Lyn.DocsTest do
  @moduledoc """
  Keeps the code in docs/*.md and README.md working: every `elixir` block must parse, every `Lyn` function it calls
  must exist with that arity, blocks that are a whole `.lynx` file must compile (Elixir and JavaScript), and links
  between the guides must lead somewhere.
  """
  use ExUnit.Case, async: false

  alias Lyn.Compiler.{FileCompiler, JsxParser}

  @root Path.expand("..", __DIR__)
  @guides Path.wildcard(Path.join(@root, "docs/*.md")) ++ [Path.join(@root, "README.md")]

  # The names a .lynx file can use without an alias, and those the guides alias in plain Elixir files
  @aliases %{
    "App" => Lyn.Http.App,
    "Admin" => Lyn.Admin,
    "AppTester" => Lyn.Testing.AppTester,
    "Auth" => Lyn.Auth,
    "Cache" => Lyn.Cache,
    "Config" => Lyn.Config.Config,
    "Context" => Lyn.Context,
    "Cors" => Lyn.Http.Cors,
    "Db" => Lyn.Db,
    "Env" => Lyn.Config.Env,
    "Html" => Lyn.Runtime.Html,
    "Islands" => Lyn.Integration.Islands,
    "Job" => Lyn.Queue.Job,
    "Live" => Lyn.Live,
    "LocalDisk" => Lyn.Storage.LocalDisk,
    "Mailer" => Lyn.Mail.Mailer,
    "Mesh" => Lyn.Service.Mesh,
    "Message" => Lyn.Mail.Message,
    "Migrator" => Lyn.Db.Migrator,
    "Model" => Lyn.Db.Model,
    "ModelQuery" => Lyn.Db.ModelQuery,
    "OAuth" => Lyn.Auth.OAuth,
    "Outbound" => Lyn.Http.Outbound,
    "Page" => Lyn.Page,
    "Permissions" => Lyn.Permissions,
    "Query" => Lyn.Db.Query,
    "Queue" => Lyn.Queue,
    "RateLimiter" => Lyn.Auth.RateLimiter,
    "Relation" => Lyn.Db.Relation,
    "Request" => Lyn.Http.Request,
    "Response" => Lyn.Http.Response,
    "RpcError" => Lyn.Runtime.RpcError,
    "S3Disk" => Lyn.Storage.S3Disk,
    "Schedule" => Lyn.Schedule,
    "Schema" => Lyn.Db.Schema,
    "SecurityHeaders" => Lyn.Http.SecurityHeaders,
    "Server" => Lyn.Http.Server,
    "ServiceAuth" => Lyn.Service.ServiceAuth,
    "Session" => Lyn.Auth.Session,
    "Storage" => Lyn.Storage,
    "Table" => Lyn.Db.Table,
    "Task" => Lyn.Schedule.Task,
    "TestResponse" => Lyn.Testing.TestResponse,
    "UploadedFile" => Lyn.Http.UploadedFile,
    "Validator" => Lyn.Validation.Validator,
    "ZIndex" => Lyn.Ui.ZIndex
  }

  for path <- @guides do
    @path path
    test "the Elixir code in #{Path.relative_to(path, @root)} works" do
      for {code, line} <- blocks(@path, "elixir") do
        where = "#{Path.relative_to(@path, @root)}:#{line}"
        quoted = if lynx_file?(code), do: compile_lynx!(code, where), else: parse_snippet!(code, where)
        assert unknown_calls(quoted) == [], "#{where} calls functions that don't exist: #{inspect(unknown_calls(quoted))}"
      end
    end
  end

  test "the Elixir examples on the admin console's own Docs tab work" do
    page = File.read!(Path.join(@root, "priv/admin_main.html"))
    blocks = Regex.scan(~r/docCodeBlock\(`(.*?)`\)/s, page, capture: :all_but_first) |> List.flatten()
    assert length(blocks) > 12

    for {block, i} <- Enum.with_index(blocks, 1) do
      # As JavaScript reads the template: a backslash is written twice
      code = String.replace(block, "\\\\", "\\")
      where = "priv/admin_main.html, example #{i}"
      quoted = if lynx_file?(code), do: compile_lynx!(code, where), else: parse_snippet!(code, where)
      assert unknown_calls(quoted) == [], "#{where} calls functions that don't exist: #{inspect(unknown_calls(quoted))}"
    end

    for word <- ["Admin::", "Auth::", "$app", "#[", "PHP ", "@admin("], do: refute(page =~ word, "PHP on the console's page: #{word}")
  end

  test "the JSON in the guides parses" do
    for path <- @guides, {code, line} <- blocks(path, "json") do
      assert match?({:ok, _}, JSON.decode(code)), "#{path}:#{line} isn't valid JSON"
    end
  end

  test "links between the guides lead somewhere" do
    for path <- @guides ++ [Path.join(@root, "llms.txt")],
        [_, target] <- Regex.scan(~r/\]\(([^)\s]+)\)/, File.read!(path)),
        not String.starts_with?(target, ["http://", "https://"]) do
      [file | anchor] = String.split(target, "#", parts: 2)
      full = if file == "", do: path, else: Path.expand(file, Path.dirname(path))
      assert File.exists?(full), "#{path} links to #{target}, which doesn't exist"

      case anchor do
        [id] -> assert id in anchors(full), "#{path} links to #{target}, but there is no such heading"
        [] -> :ok
      end
    end
  end

  # A block that declares functions at the left margin is a whole .lynx file, unless they belong in a Plug or an OTP
  # application
  defp lynx_file?(code) do
    Regex.match?(~r/^(def|defp|defcomponent) /m, code) and not Regex.match?(~r/\b(conn|Supervisor|deps)\b/, code)
  end

  defp compile_lynx!(code, where) do
    name = "DocsBlock" <> Integer.to_string(:erlang.phash2({where, code}))
    unit = FileCompiler.compile_source(code, file: "#{where}.lynx", namespace: "Lyn.DocsTest.#{name}")

    {result, diagnostics} =
      Code.with_diagnostics(fn ->
        try do
          {:ok, Code.compile_string(unit.elixir_code, where)}
        rescue
          e -> {:error, Exception.message(e)}
        end
      end)

    errors = for %{severity: :error, message: m} <- diagnostics, do: m
    assert match?({:ok, _}, result), "#{where} doesn't compile: #{inspect(errors)}"
    {:ok, modules} = result

    for {mod, _} <- modules do
      :code.purge(mod)
      :code.delete(mod)
    end

    assert_js!(unit.js_code, where)
    Code.string_to_quoted!(unit.elixir_code)
  end

  defp assert_js!("", _where), do: :ok

  defp assert_js!(js, where) do
    if node = System.find_executable("node") do
      tmp = Path.join(System.tmp_dir!(), "lyn-docs-#{System.unique_integer([:positive])}.js")
      File.write!(tmp, js)
      script = "try { new Function(require('fs').readFileSync(process.argv[1], 'utf8')) } catch (e) { console.log(e.message) }"
      {out, _} = System.cmd(node, ["-e", script, tmp])
      File.rm!(tmp)
      assert out == "", "#{where} makes JavaScript that doesn't parse: #{out}"
    end

    # What the browser has no version of compiles to a lookup that fails when it runs
    assert Regex.scan(~r/__pe\.fn\["[^"]+"\]\(/, js) == [], "#{where} uses something the browser doesn't have"
  end

  defp parse_snippet!(code, where) do
    {template, nodes} = JsxParser.extract(code, where)
    quoted = Code.string_to_quoted!(template, file: where)
    [quoted | for({_, node} <- nodes, expr <- expressions(node), do: Code.string_to_quoted!(expr, file: where))]
  end

  defp expressions(%{attributes: attrs, children: children}) do
    for(%{value: %{code: code}} <- attrs, do: Lyn.Compiler.ClientEmitter.preprocess_js_arrows(code)) ++
      Enum.flat_map(children, fn
        %{attributes: _} = element -> expressions(element)
        %{code: code} -> [code]
        _text -> []
      end)
  end

  defp unknown_calls(quoted) do
    quoted = Macro.prewalk(quoted, &unpipe/1)

    {_, found} =
      Macro.prewalk(quoted, [], fn
        {{:., _, [{:__aliases__, _, parts}, fun]}, _, args} = node, acc when is_atom(fun) and is_list(args) ->
          {node, if(exists?(parts, fun, length(args)), do: acc, else: ["#{Enum.join(parts, ".")}.#{fun}/#{length(args)}" | acc])}

        node, acc ->
          {node, acc}
      end)

    Enum.uniq(found)
  end

  defp unpipe({:|>, _, [left, {fun, meta, args}]}) when is_list(args), do: {fun, meta, [unpipe(left) | args]}
  # `&Mod.fun/2` is a call with two arguments
  defp unpipe({:&, _, [{:/, _, [{{:., _, _} = dot, meta, []}, arity]}]}) when is_integer(arity) do
    {dot, meta, List.duplicate(nil, arity)}
  end

  defp unpipe(node), do: node

  # Only Lyn's own modules are checked: a guide may call its example's modules, Plug or Elixir's library
  defp exists?([first | _] = parts, fun, arity) when is_atom(first) do
    name = Enum.map_join(parts, ".", &Atom.to_string/1)

    mod =
      cond do
        Map.has_key?(@aliases, name) -> @aliases[name]
        first == :Lyn -> Module.concat(parts)
        true -> nil
      end

    is_nil(mod) or fun in [:{}, :__struct__] or (Code.ensure_loaded?(mod) and function_exported?(mod, fun, arity)) or
      (mod == Lyn.Schedule.Task and function_exported?(Task, fun, arity))
  end

  defp exists?(_, _, _), do: true

  defp blocks(path, lang) do
    path
    |> File.read!()
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.reduce({nil, []}, fn
      {"```" <> rest, n}, {nil, done} -> {{String.trim(rest), n + 1, []}, done}
      {"```", _}, {{l, n, lines}, done} -> {nil, [{l, Enum.join(Enum.reverse(lines), "\n"), n} | done]}
      {line, _}, {{l, n, lines}, done} -> {{l, n, [line | lines]}, done}
      _, acc -> acc
    end)
    |> elem(1)
    |> Enum.reverse()
    |> Enum.flat_map(fn {l, code, n} -> if l == lang, do: [{code, n}], else: [] end)
  end

  # As GitHub makes them: lowercase, without punctuation, spaces to dashes
  defp anchors(path) do
    for [_, title] <- Regex.scan(~r/^#+ (.+)$/m, File.read!(path)) do
      title |> String.downcase() |> String.replace(~r/[^\p{L}\p{N}\s_-]/u, "") |> String.trim() |> String.replace(" ", "-")
    end
  end
end
