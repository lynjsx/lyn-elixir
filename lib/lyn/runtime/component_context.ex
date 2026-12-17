defmodule Lyn.Runtime.ComponentContext do
  @moduledoc """
  Per-component render context tracking reactive state, captured server props,
  `sendOnly` projection (H-24), remembered server calls, `live()` channels, and
  H-27 hardened embedded JSON state serialization (`<script data-pe-state>`).
  """

  alias Lyn.Context
  alias Lyn.Live
  alias Lyn.Runtime.{Handler, Html, RawHtml}

  defstruct id: nil,
            component_name: nil,
            plain: false,
            interactive: false,
            state: %{},
            captured: %{},
            read_paths: nil,
            calls: %{},
            live: %{},
            ref: nil

  def new(id, component_name, opts \\ []) do
    plain = Keyword.get(opts, :plain, false)
    ref = make_ref()

    ctx = %__MODULE__{
      id: id,
      component_name: component_name,
      plain: plain,
      ref: ref
    }

    Process.put({:lyn_ctx, ref}, ctx)
    ref
  end

  def get(ref), do: Process.get({:lyn_ctx, ref})
  def update(ref, fun) do
    ctx = Process.get({:lyn_ctx, ref})
    updated = fun.(ctx)
    Process.put({:lyn_ctx, ref}, updated)
    updated
  end

  def cleanup(ref), do: Process.delete({:lyn_ctx, ref})

  def mark_interactive(ref) do
    update(ref, &%{&1 | interactive: true})
    :ok
  end

  def send_only(ref, paths) when is_list(paths) do
    update(ref, &%{&1 | read_paths: paths})
    :ok
  end

  def state(ref, var_name, initial) do
    assert_browser_safe!(initial, "state '#{var_name}'")

    update(ref, fn ctx ->
      %{ctx | interactive: true, state: Map.put(ctx.state, to_string(var_name), initial)}
    end)

    initial
  end

  def context(ref, var_name, key, default) do
    ctx = get(ref)
    val = Context.use_context(to_string(key), default, ctx.component_name)
    assert_browser_safe!(val, "context '#{key}'")

    update(ref, fn c ->
      %{c | interactive: true, state: Map.put(c.state, to_string(var_name), val)}
    end)

    val
  end

  def live(ref, var_name, channel, initial, rpc_fqn \\ nil, rpc_args \\ []) do
    assert_browser_safe!(initial, "live '#{var_name}'")
    cursor = if Code.ensure_loaded?(Live), do: Live.latest_cursor(), else: 0

    entry =
      %{"channel" => to_string(channel), "cursor" => cursor}
      |> then(fn m -> if rpc_fqn, do: Map.merge(m, %{"rpc" => rpc_fqn, "args" => rpc_args}), else: m end)

    update(ref, fn ctx ->
      %{
        ctx
        | interactive: true,
          state: Map.put(ctx.state, to_string(var_name), initial),
          live: Map.put(ctx.live, to_string(var_name), entry)
      }
    end)

    initial
  end

  def live_auto(ref, var_name, loader_fn, rpc_fqn \\ nil, rpc_args \\ []) when is_function(loader_fn, 0) do
    {initial, channels} =
      if Code.ensure_loaded?(Live) do
        Live.track_reads(loader_fn)
      else
        {loader_fn.(), []}
      end

    assert_browser_safe!(initial, "live '#{var_name}'")
    cursor = if Code.ensure_loaded?(Live), do: Live.latest_cursor(), else: 0

    entry =
      %{"channels" => channels, "cursor" => cursor}
      |> then(fn m -> if rpc_fqn, do: Map.merge(m, %{"rpc" => rpc_fqn, "args" => rpc_args}), else: m end)

    update(ref, fn ctx ->
      %{
        ctx
        | interactive: true,
          state: Map.put(ctx.state, to_string(var_name), initial),
          live: Map.put(ctx.live, to_string(var_name), entry)
      }
    end)

    initial
  end

  def call_hook(ref, slots, initial, captures \\ %{}) do
    assert_browser_safe!(initial, "call() initial value")
    capture_map(ref, captures)

    update(ref, fn ctx ->
      s =
        ctx.state
        |> maybe_put_slot(slots["data"], initial)
        |> maybe_put_slot(slots["status"], "idle")
        |> maybe_put_slot(slots["error"], nil)
        |> maybe_put_slot(slots["loading"], false)
        |> maybe_put_slot(slots["progress"], 0)

      %{ctx | interactive: true, state: s}
    end)

    noop = fn -> nil end
    loading_init = Process.get(:lyn_call_loading_init, false)
    {initial, "idle", nil, loading_init, noop, 0}
  end

  defp maybe_put_slot(state, nil, _val), do: state
  defp maybe_put_slot(state, "", _val), do: state
  defp maybe_put_slot(state, name, val), do: Map.put(state, name, val)

  def capture(ref, name, val) do
    update(ref, fn ctx ->
      %{ctx | captured: Map.put(ctx.captured, to_string(name), val)}
    end)

    :ok
  end

  def capture_map(ref, map) when is_map(map) do
    Enum.each(map, fn {k, v} -> capture(ref, k, v) end)
  end

  @doc """
  The props the browser gets: of what its code can read, what this visitor's page can come to read
  (`Lyn.Compiler.Flow`). `decisions` are the conditions that read no state, as functions: the answers are kept, and only
  those the formulas ask for are computed. `nodes` are the formulas, `%{id => {decision, if true, if false}}`, with 1
  for always and 0 for never.
  """
  def send_reads(ref, nodes, decisions, reads) do
    name = get(ref).component_name

    {props, _answers} =
      Enum.reduce(reads, {%{}, %{}}, fn read, {props, answers} ->
        {wanted, answers} = holds(elem(read, tuple_size(read) - 1), nodes, decisions, answers, name)

        case read do
          _ when not wanted ->
            {props, answers}

          {:decision, id, _} ->
            {answer, answers} = answer(id, decisions, answers, name)
            {Map.put(props, "?#{id}", {:all, if(answer in [nil, false], do: answer, else: true)}), answers}

          {:value, key, fun, _} ->
            {Map.put(props, key, {:all, attempt(fun, name, "value")}), answers}

          {:local, key, path, value, _} ->
            {Map.update(props, key, {path_spec(path), value}, fn {spec, v} -> {merge_spec(spec, path_spec(path)), v} end), answers}
        end
      end)

    update(ref, fn ctx ->
      captured = Map.new(props, fn {k, {spec, v}} -> {k, v |> only(spec) |> browser_form()} end)
      %{ctx | captured: Map.merge(ctx.captured, captured), read_paths: nil}
    end)

    :ok
  end

  defp holds(1, _, _, answers, _), do: {true, answers}
  defp holds(0, _, _, answers, _), do: {false, answers}

  defp holds(node, nodes, decisions, answers, name) do
    {id, yes, no} = Map.fetch!(nodes, node)
    {a, answers} = answer(id, decisions, answers, name)
    holds(if(a in [nil, false], do: no, else: yes), nodes, decisions, answers, name)
  end

  defp answer(id, decisions, answers, name) do
    case answers do
      %{^id => a} ->
        {a, answers}

      _ ->
        a = attempt(Map.fetch!(decisions, id), name, "condition")
        {a, Map.put(answers, id, a)}
    end
  end

  # Code of a branch the page doesn't show yet. Where it can't run (user.role without a user), it counts as nil.
  defp attempt(fun, name, what) do
    fun.()
  rescue
    e ->
      require Logger
      Logger.debug("[Lyn] a #{what} in <#{name}> that a state change could ask for failed: #{Exception.message(e)}")
      nil
  end

  defp path_spec([]), do: :all
  defp path_spec([:none]), do: %{}
  defp path_spec([k | rest]), do: %{k => path_spec(rest)}

  defp merge_spec(:all, _), do: :all
  defp merge_spec(_, :all), do: :all
  defp merge_spec(a, b), do: Map.merge(a, b, fn _, x, y -> merge_spec(x, y) end)

  # The fields of a map that are read, whether its keys are strings or atoms
  defp only(value, :all), do: value
  defp only(%Lyn.Db.Model{} = rec, spec), do: only(Lyn.Db.Model.to_map(rec), spec)

  defp only(list, %{"*" => spec}) when is_list(list), do: Enum.map(list, &only(&1, spec))
  # (a map whose pairs are walked)
  defp only(map, %{"*" => _}), do: map

  defp only(map, spec) when is_map(map) and not is_struct(map) do
    for {k, v} <- map, is_binary(k) or is_atom(k), sub = Map.get(spec, to_string(k)), into: %{}, do: {k, only(v, sub)}
  end

  defp only(value, _spec), do: value

  # The browser has no tuples or ranges: it gets lists
  defp browser_form(t) when is_tuple(t), do: t |> Tuple.to_list() |> browser_form()
  defp browser_form(%Range{} = r), do: Enum.to_list(r)
  defp browser_form(l) when is_list(l), do: Enum.map(l, &browser_form/1)
  defp browser_form(m) when is_map(m) and not is_struct(m), do: Map.new(m, fn {k, v} -> {k, browser_form(v)} end)
  defp browser_form(v), do: v

  def handler(ref, id, captures \\ %{}) do
    capture_map(ref, captures)
    ctx = get(ref)
    Handler.new(ctx.id, id)
  end

  def reactive_text(ref, binding_id, value, captures \\ %{}) do
    capture_map(ref, captures)
    ctx = get(ref)
    rendered = Html.text(value)

    if ctx.plain do
      RawHtml.new(rendered)
    else
      RawHtml.new("<!--pe:t:#{binding_id}-->#{rendered}<!--/pe:t:#{binding_id}-->")
    end
  end

  def reactive_block(ref, binding_id, rendered_val, captures \\ %{}) do
    capture_map(ref, captures)
    ctx = get(ref)
    rendered = Html.render_children(rendered_val)

    if ctx.plain do
      RawHtml.new(rendered)
    else
      RawHtml.new("<!--pe:b:#{binding_id}-->#{rendered}<!--/pe:b:#{binding_id}-->")
    end
  end

  def record_call(ref, fqn, args, result) do
    assert_browser_safe!(result, "server call '#{fqn}'")
    key = "#{fqn}:#{JSON.encode!(args)}"

    update(ref, fn ctx ->
      %{ctx | calls: Map.put(ctx.calls, key, result)}
    end)

    result
  end

  @doc "Wraps rendered component HTML with `data-pe-id`/`data-pe-comp` and `<script data-pe-state>`."
  def wrap_output(ref, rendered) do
    ctx = get(ref)
    html = Html.render_children(rendered)

    cond do
      not ctx.interactive ->
        RawHtml.new(html)

      ctx.plain ->
        wrap_plain(ctx, html)

      true ->
        projected_props = project_captured(ctx.captured, ctx.read_paths)
        assert_browser_safe!(projected_props, "captured props")

        payload =
          %{
            "component" => ctx.component_name,
            "state" => ctx.state,
            "props" => projected_props
          }
          |> then(fn p -> if map_size(ctx.calls) > 0, do: Map.put(p, "calls", ctx.calls), else: p end)
          |> then(fn p -> if map_size(ctx.live) > 0, do: Map.put(p, "live", ctx.live), else: p end)

        json = encode_safe_json(payload)
        root_attrs = " data-pe-id=\"#{Html.escape(ctx.id)}\" data-pe-comp=\"#{Html.escape(ctx.component_name)}\""
        wrapped_html = inject_root_attributes(html, root_attrs)
        script = "<script type=\"application/json\" data-pe-state=\"#{Html.escape(ctx.id)}\">#{json}</script>"
        RawHtml.new(wrapped_html <> script)
    end
  end

  defp wrap_plain(ctx, html) do
    if map_size(ctx.state) == 0 do
      RawHtml.new(html)
    else
      json = encode_safe_json(ctx.state)
      attr = " data-pe-s=\"#{Html.escape(json)}\""
      RawHtml.new(inject_root_attributes(html, attr))
    end
  end

  @doc """
  H-27: Safe JSON encoding for embedded `<script>` tags — escapes `<`, `>`, `&`, `'`,
  U+2028, U+2029, and replaces invalid UTF-8 bytes so state never causes XSS or HTTP 500.
  """
  def encode_safe_json(value) do
    sanitized = sanitize_json_value(value)

    sanitized
    |> JSON.encode!()
    |> String.replace("<", "\\u003c")
    |> String.replace(">", "\\u003e")
    |> String.replace("&", "\\u0026")
    |> String.replace("'", "\\u0027")
    |> String.replace(<<0xE2, 0x80, 0xA8>>, "\\u2028")
    |> String.replace(<<0xE2, 0x80, 0xA9>>, "\\u2029")
  end

  defp sanitize_json_value(s) when is_binary(s) do
    if String.valid?(s), do: s, else: sanitize_utf8(s)
  end

  defp sanitize_json_value(m) when is_map(m) and not is_struct(m) do
    Map.new(m, fn {k, v} -> {sanitize_json_value(to_string(k)), sanitize_json_value(v)} end)
  end

  defp sanitize_json_value(l) when is_list(l), do: Enum.map(l, &sanitize_json_value/1)
  defp sanitize_json_value(a) when is_atom(a) and a not in [nil, true, false], do: Atom.to_string(a)
  defp sanitize_json_value(%Lyn.Db.Model{} = rec), do: sanitize_json_value(Lyn.Db.Model.to_map(rec))
  defp sanitize_json_value(other), do: other

  defp sanitize_utf8(bin) do
    bin
    |> :unicode.characters_to_binary(:utf8, :utf8)
    |> case do
      valid when is_binary(valid) ->
        valid

      {:incomplete, good, _rest} ->
        good <> "\uFFFD"

      {:error, good, rest} ->
        skip = if byte_size(rest) > 1, do: binary_part(rest, 1, byte_size(rest) - 1), else: <<>>
        good <> "\uFFFD" <> sanitize_utf8(skip)
    end
  end

  def assert_browser_safe!(val, label, depth \\ 0) do
    if depth > 64 do
      raise ArgumentError, "#{label} exceeds maximum nesting depth (64)"
    end

    cond do
      is_nil(val) or is_boolean(val) or is_integer(val) or is_float(val) or is_binary(val) or is_atom(val) ->
        :ok

      is_list(val) ->
        Enum.each(val, &assert_browser_safe!(&1, label, depth + 1))

      match?(%RawHtml{}, val) or match?(%Handler{}, val) ->
        raise ArgumentError, "#{label} cannot contain #{inspect(val.__struct__)} in browser state"

      match?(%Lyn.Db.Model{}, val) ->
        :ok

      is_map(val) and not is_struct(val) ->
        Enum.each(val, fn {_k, v} -> assert_browser_safe!(v, label, depth + 1) end)

      is_function(val) ->
        raise ArgumentError, "#{label} cannot contain closures/functions in browser state"

      true ->
        raise ArgumentError, "#{label} contains non-JSON-serializable value: #{inspect(val)}"
    end
  end

  # H-24: Project captured server props down to only the keys browser expressions actually read.
  # nil = no projection configured (legacy/manual usage); [] = compiler proved 0 props are read -> send %{}.
  defp project_captured(captured, nil), do: captured
  defp project_captured(_captured, []), do: %{}

  defp project_captured(captured, read_paths) do
    grouped =
      Enum.reduce(read_paths, %{}, fn path, acc ->
        case String.split(path, ".", parts: 2) do
          [var] -> Map.put(acc, var, :all)
          [var, sub] ->
            Map.update(acc, var, [sub], fn
              :all -> :all
              list -> [sub | list]
            end)
        end
      end)

    Enum.reduce(captured, %{}, fn {k, v}, acc ->
      case Map.get(grouped, k) do
        nil -> acc
        :all -> Map.put(acc, k, v)
        subs -> Map.put(acc, k, project_value(v, subs))
      end
    end)
  end

  defp project_value(val, _subs) when not is_map(val) and not is_list(val), do: val

  defp project_value(list, subs) when is_list(list) do
    # If sub-paths start with "*", project each element
    star_subs =
      subs
      |> Enum.filter(&String.starts_with?(&1, "*."))
      |> Enum.map(&String.replace_prefix(&1, "*.", ""))

    if star_subs != [] do
      Enum.map(list, &project_value(&1, star_subs))
    else
      list
    end
  end

  defp project_value(map, subs) when is_map(map) and not is_struct(map) do
    nested =
      Enum.reduce(subs, %{}, fn path, acc ->
        case String.split(path, ".", parts: 2) do
          [k] -> Map.put(acc, k, :all)
          [k, rest] ->
            Map.update(acc, k, [rest], fn
              :all -> :all
              l -> [rest | l]
            end)
        end
      end)

    Enum.reduce(nested, %{}, fn {k, spec}, acc ->
      if Map.has_key?(map, k) do
        v = Map.get(map, k)
        Map.put(acc, k, if(spec == :all, do: v, else: project_value(v, spec)))
      else
        acc
      end
    end)
  end

  defp project_value(val, _subs), do: val

  defp inject_root_attributes(html, attrs) do
    trimmed = String.trim(html)

    case Regex.run(~r/^<([A-Za-z][A-Za-z0-9\-]*)\b([^>]*)>/, trimmed, return: :index) do
      [{0, open_len}, {t_start, t_len}, _] ->
        tag = binary_part(trimmed, t_start, t_len)
        open_tag = binary_part(trimmed, 0, open_len)
        self_closing? = String.ends_with?(open_tag, "/>")

        if not self_closing? and single_root_element?(trimmed, tag, open_len) and
             not String.contains?(open_tag, "data-pe-id=") do
          insert_pos = open_len - 1
          binary_part(trimmed, 0, insert_pos) <> attrs <> binary_part(trimmed, insert_pos, byte_size(trimmed) - insert_pos)
        else
          "<div#{attrs} style=\"display:contents\">#{html}</div>"
        end

      _ ->
        "<div#{attrs} style=\"display:contents\">#{html}</div>"
    end
  end

  defp single_root_element?(trimmed, tag, open_len) do
    close_tag = "</#{tag}>"
    String.ends_with?(String.downcase(trimmed), String.downcase(close_tag)) and
      balanced_single_root?(trimmed, String.downcase(tag), open_len, byte_size(trimmed) - byte_size(close_tag))
  end

  defp balanced_single_root?(html, tag, start_pos, end_pos) do
    inner = binary_part(html, start_pos, max(0, end_pos - start_pos))
    re = Regex.compile!("<(\\/?)#{Regex.escape(tag)}\\b[^>]*>", "i")

    {depth, hit_zero?} =
      Regex.scan(re, inner)
      |> Enum.reduce({1, false}, fn
        [full, ""], {d, z} ->
          if String.ends_with?(full, "/>"), do: {d, z}, else: {d + 1, z}

        [_full, "/"], {d, z} ->
          nd = d - 1
          {nd, z or nd <= 0}
      end)

    depth == 1 and not hit_zero?
  end
end
