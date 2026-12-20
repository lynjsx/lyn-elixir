defmodule Lyn.Runtime.BrowserFunctions do
  @moduledoc """
  Tree-shaker over `runtime/dist/elixir.json`: inspects compiled component JS for
  `__pe.php.<name>` calls, computes transitive closure over `needs`, and emits only
  the helpers and functions actually used by the page.
  """

  alias Lyn.State

  @ns :browser_functions

  def manifest do
    case State.get_global(@ns, :elixir_json) do
      nil ->
        path = find_dist_file!("elixir.json")
        data = path |> File.read!() |> JSON.decode!()
        State.put_global(@ns, :elixir_json, data)
        data

      data ->
        data
    end
  end

  def for_js(component_js) when is_binary(component_js) do
    m = manifest()
    fns_map = m["functions"] || %{}
    helpers_map = m["helpers"] || %{}
    needs_map = m["needs"] || %{}

    roots =
      Regex.scan(~r/__pe\.php\.([A-Za-z_]\w*)/, component_js)
      |> Enum.map(fn [_, name] -> name end)
      |> Enum.filter(&Map.has_key?(fns_map, &1))
      |> Enum.uniq()

    if roots == [] do
      ""
    else
      all_needed = collect_closure(roots, needs_map, MapSet.new())

      used_helpers =
        helpers_map
        |> Map.keys()
        |> Enum.filter(&MapSet.member?(all_needed, &1))
        |> Enum.sort()
        |> Enum.map_join("", &Map.fetch!(helpers_map, &1))

      used_fns =
        fns_map
        |> Map.keys()
        |> Enum.filter(&MapSet.member?(all_needed, &1))
        |> Enum.sort()
        |> Enum.map_join(",", &Map.fetch!(fns_map, &1))

      "__pe.php.extend((#{m["params"]})=>{#{used_helpers}return{#{used_fns}}});"
    end
  end

  defp collect_closure([], _needs, seen), do: seen

  defp collect_closure([name | rest], needs, seen) do
    if MapSet.member?(seen, name) do
      collect_closure(rest, needs, seen)
    else
      deps = Map.get(needs, name, [])
      collect_closure(deps ++ rest, needs, MapSet.put(seen, name))
    end
  end

  def find_dist_file!(filename) do
    candidates = [
      Path.join([System.get_env("LYN_PACKAGE_ROOT") || "", "runtime", "dist", filename]),
      Path.expand("../../../runtime/dist/#{filename}", __DIR__),
      Path.expand("../../runtime/dist/#{filename}", __DIR__),
      Path.join([File.cwd!(), "runtime", "dist", filename])
    ]

    Enum.find(candidates, fn p -> p != "" and File.regular?(p) end) ||
      raise RuntimeError, "Browser runtime file runtime/dist/#{filename} not found (run `npm run build`)"
  end
end

defmodule Lyn.Runtime.BrowserRuntime do
  @moduledoc """
  Loads prebuilt minified browser runtime files (`runtime/dist/*.js`), computes cache-busting
  version hashes, detects on-demand optional modules (`blocks`, `components`, `context`,
  `live`, `call`, `server`), and assembles component script bundles.
  """

  alias Lyn.Runtime.BrowserFunctions
  alias Lyn.State

  @ns :browser_runtime
  @served_parts MapSet.new(["lyn", "nav", "hmr"])
  @optional_modules [
    {"blocks", ~r/__pe\.(?:h|frag|l|t|c)\(|\bblocks:\s*\{/},
    {"components", ~r/__pe\.c\(/},
    {"context", ~r/\bcontext:\s*\{/},
    {"live", ~r/\blive:\s*true\b/},
    {"call", ~r/\bcalls:\s*\[/},
    {"server", ~r/__lyn\.(?:callServer|serverValue)\(|\blive:\s*true\b/}
  ]

  def part?(name), do: MapSet.member?(@served_parts, to_string(name))

  def script(part \\ "lyn") do
    name = if part in [nil, ""], do: "lyn", else: to_string(part)

    case State.get_global(@ns, {:script, name}) do
      nil ->
        code = BrowserFunctions.find_dist_file!("#{name}.js") |> File.read!()
        State.put_global(@ns, {:script, name}, code)
        code

      code ->
        code
    end
  end

  @doc """
  The hash of the built runtime files, which pages link as `?v=`. It changes whenever one of them does, so a page
  from after an upgrade never runs with a script the browser kept from before it.
  """
  def version do
    case State.get_global(@ns, :version) do
      nil ->
        names = ["lyn.js", "nav.js", "hmr.js"] ++ Enum.map(@optional_modules, fn {n, _} -> "#{n}.js" end) ++ ["elixir.json"]
        raw = Enum.map(names, fn n -> [n, 0, BrowserFunctions.find_dist_file!(n) |> File.read!(), 0] end)
        v = :crypto.hash(:sha256, raw) |> Base.encode16(case: :lower) |> binary_part(0, 12)
        State.put_global(@ns, :version, v)
        v

      v ->
        v
    end
  end

  def needed_modules(component_js) when is_binary(component_js) do
    @optional_modules
    |> Enum.filter(fn {_name, re} -> Regex.match?(re, component_js) end)
    |> Enum.map(fn {name, _} -> name end)
  end

  def with_components(component_js, opts \\ []) when is_binary(component_js) do
    rpc_url = Keyword.get(opts, :rpc_url)
    hmr_url = Keyword.get(opts, :hmr_url)

    prelude =
      [
        if(rpc_url, do: "window.__lyn&&(window.__lyn.rpcUrl=#{JSON.encode!(rpc_url)});", else: ""),
        if(hmr_url, do: "window.__lyn&&window.__lyn.hot&&window.__lyn.hot(#{JSON.encode!(hmr_url)});", else: "")
      ]
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("\n")

    modules_js =
      component_js
      |> needed_modules()
      |> Enum.map_join("\n", &script/1)

    builtins_js = BrowserFunctions.for_js(component_js)

    [prelude, modules_js, builtins_js, component_js]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n")
  end

  # Between the components of a page while debugging, each of which is a script of its own with its own source map
  @next_script "\n//# lyn: next script\n"

  def join_debug_scripts(scripts), do: Enum.join(scripts, @next_script)

  @doc "The script tags for what `ComponentRegistry.collect_scripts/1` gives: one, or while debugging one per component."
  def components_tag(js) do
    js |> String.split(@next_script) |> Enum.map_join(&"<script data-lyn-components>#{escape_inline_script(&1)}</script>")
  end

  def debug_tools do
    "window.__lyn&&(window.__lyn.islands=()=>Array.from(document.querySelectorAll('[data-pe-id]')).map(el=>({id:el.dataset.peId,component:el.dataset.peComp,state:el.__peState,el})));"
  end

  def escape_inline_script(js) when is_binary(js) do
    js
    |> String.replace(~r/<\/script/i, "<\\/script")
    |> String.replace("<!--", "<\\!--")
  end
end
