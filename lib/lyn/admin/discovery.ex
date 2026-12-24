defmodule Lyn.Admin.Discovery do
  @moduledoc """
  The panels of the Admin Console: functions marked `@admin`, endpoints and functions that look like an administrator's
  by their address, name or guard, and what `Lyn.Admin.register/3` added; each with the form it takes, and all in tabs.
  """

  alias Lyn.{Admin, Project}
  alias Lyn.Http.Attributes
  alias Lyn.Runtime.{Helpers, ServerRegistry}

  # Tabs of the page itself
  @own_slugs ~w(overview rbac docs)

  @doc """
  `{groups, items, handlers}`, the first two as `api/schema` sends them. `handlers` has for each item's id what runs it:
  `{:function, meta}` or `{:registered, handler}`. Options: `auto_discover: false`, `include_all: true`, and `show: fn item
  -> ... end` for the items to leave out.
  """
  def find(%Project{} = project, opts \\ []) do
    found = (endpoints(project, opts) ++ functions(project, opts) ++ registered(project)) |> Enum.filter(fn {item, _} -> Keyword.get(opts, :show, fn _ -> true end).(item) end)
    items = found |> Enum.map(&elem(&1, 0)) |> Enum.sort_by(&{&1["order"], String.downcase(&1["title"]), &1["id"]})
    groups = groups(items)
    slugs = Map.new(groups, &{String.downcase(&1["name"]), &1["slug"]})
    items = Enum.map(items, &Map.put(&1, "groupSlug", slugs[String.downcase(&1["group"])]))
    {groups, items, Map.new(found, fn {item, handler} -> {item["id"], handler} end)}
  end

  # --- Where panels come from -------------------------------------------------------------------------------------------

  defp endpoints(project, opts) do
    for endpoint <- Project.route_table(project).endpoints,
        meta = endpoint.function,
        {options, discovery} <- [chosen(meta, endpoint.path, endpoint.method, opts)] do
      {item(project, "endpoint:#{endpoint.method}:#{endpoint.path}", "endpoint", meta, options, discovery, endpoint.method, endpoint.path), {:function, ServerRegistry.get(meta.fqn) || meta}}
    end
  end

  # What is marked @admin is run by the console itself. Any other function only counts when it is open to RPC, so when a
  # page calls it: a helper that happens to be named `admin_something` never becomes a button
  defp functions(project, opts) do
    for meta <- ServerRegistry.all(), meta.route == nil, is_map(meta.admin) or ServerRegistry.callable?(meta), {options, discovery} <- [chosen(meta, nil, "POST", opts)] do
      kind = if is_map(meta.admin), do: "admin_rpc", else: "rpc"
      {item(project, "#{kind}:#{meta.fqn}", kind, meta, options, discovery, "POST", nil), {:function, meta}}
    end
  end

  defp registered(project) do
    for {id, entry} <- Admin.registered(), entry.options[:hidden] != true do
      type = Admin.type!(entry.options[:type]) || "action"
      params = registered_params(entry.options)
      {assemble("registered:#{id}", "admin_rpc", id, entry.options, type, params, "registered", "POST", nil, defined_in(project, entry.handler), []), {:registered, entry.handler}}
    end
  end

  # The options of a function that is in the console, and why it is; anything else when it isn't
  defp chosen(%{admin: %{hidden: true}}, _path, _method, _opts), do: nil
  defp chosen(%{admin: %{} = options}, _path, _method, _opts), do: {options, "attribute"}

  defp chosen(meta, path, method, opts) do
    cond do
      Keyword.get(opts, :auto_discover, true) and convention?(meta, path) -> {inferred(meta, path, method), "convention"}
      opts[:include_all] -> {inferred(meta, path, method), "all"}
      true -> nil
    end
  end

  defp convention?(meta, path) do
    address = String.downcase(path || "")
    ability = meta.auth && meta.auth.ability

    address in ["/admin", "/api/admin"] or String.contains?(address, "/admin/") or
      String.starts_with?(String.downcase(meta.name), "admin_") or String.contains?(String.downcase(meta.fqn), ".admin.") or
      (is_binary(ability) and String.contains?(String.downcase(ability), "admin"))
  end

  # --- What a function without @admin is, by its name -------------------------------------------------------------------

  defp inferred(meta, path, method) do
    danger = method == "DELETE" or meta.name =~ ~r/delete|remove|purge|prune|flush|revoke|reset|drop|destroy|ban|suspend/i
    title = Helpers.humanize(meta.name)
    %{group: group_of(meta, path), type: type_of(meta, path, method), danger: danger, confirm: if(danger, do: "Are you sure you want to run #{title}?")}
  end

  # /api/admin/users/{id} and the functions of App.Ui.Users are in the tab Users
  defp group_of(meta, nil) do
    folder = meta.fqn |> String.split(".") |> Enum.drop(-1) |> List.last()
    if folder == nil or String.downcase(folder) in ~w(ui api actions admin), do: "General", else: Helpers.humanize(folder)
  end

  defp group_of(_meta, path) do
    path
    |> String.split("/", trim: true)
    |> Enum.reject(&String.starts_with?(&1, "{"))
    |> Enum.drop_while(&(String.downcase(&1) in ["api", "admin"]))
    |> case do
      [first | _] -> Helpers.humanize(first)
      [] -> "General"
    end
  end

  defp type_of(meta, path, method) do
    name = String.downcase(meta.name)
    params = Enum.reject(meta.params || [], &request?/1)

    cond do
      Enum.any?(params, &upload?/1) and "#{name} #{path}" =~ ~r/import|csv|bulk/i -> "import"
      name =~ ~r/\A(?:import_|csv_import|bulk_import)/ -> "import"
      name =~ ~r/stats|metrics|kpi|summary|overview|counts/ -> "stats"
      name =~ ~r/audit|logs?|activity|activities|events|feed|history/ -> "log"
      name =~ ~r/chart|breakdown|series|trend|distribution/ -> "chart"
      name =~ ~r/health|status|info|config|detail|inspect|get_|show_/ -> "detail"
      method == "GET" or name =~ ~r/\A(?:list_|all_|search_|find_|browse_|fetch_)/ -> "table"
      method == "DELETE" or name =~ ~r/\A(?:delete_|remove_|purge_|prune_|clear_|reset_|flush_|run_|trigger_|dispatch_|revoke_|suspend_|ban_)/ -> "action"
      params != [] -> "form"
      true -> "action"
    end
  end

  # --- An item ----------------------------------------------------------------------------------------------------------

  defp item(project, id, kind, meta, options, discovery, method, path) do
    type = options[:type] || type_of(meta, path, method)
    params = params(meta, options[:fields], path, method)
    options = if blank?(options[:group]), do: Map.put(options, :group, group_of(meta, path)), else: options
    options = options |> Map.put_new(:danger, meta.name =~ ~r/delete|purge|reset|drop/i) |> Map.put_new(:ability, meta.auth && meta.auth.ability)
    options = if blank?(options[:description]), do: Map.put(options, :description, comment_above(meta)), else: options
    source = "#{Project.display(project, to_string(meta.file))}:#{meta.line}"
    assemble(id, kind, meta.fqn, options, to_string(type), params, discovery, method, path, source, Attributes.describe(meta))
  end

  defp assemble(id, kind, name, options, type, params, discovery, method, path, source, attributes) do
    asks? = Enum.any?(params, &(&1["required"] and &1["default"] in [nil, ""]))
    short = if kind == "admin_rpc" and discovery == "registered", do: name, else: name |> String.split(".") |> List.last()

    %{
      "id" => id,
      "kind" => kind,
      "group" => text(options[:group], "General"),
      "groupSlug" => "",
      "groupOrder" => options[:group_order],
      "type" => type,
      "title" => text(options[:title], Helpers.humanize(short)),
      "description" => text(options[:description], ""),
      "icon" => text(options[:icon], ""),
      "order" => options[:order] || 100,
      "ability" => options[:ability] && to_string(options[:ability]),
      "method" => method,
      "path" => path,
      "fn" => name,
      "placeholders" => placeholders(path),
      "hasUpload" => Enum.any?(params, &(&1["input"] == "file")),
      "params" => params,
      "columns" => options[:columns] |> List.wrap() |> Enum.map(&to_string/1),
      "attributes" => attributes,
      "source" => source,
      "confirm" => if(blank?(options[:confirm]), do: nil, else: to_string(options[:confirm])),
      "danger" => options[:danger] === true,
      # (what the page runs again with every Refresh: never what changes something, whatever the app says)
      "autoLoad" =>
        Admin.default_auto_load(type) and if(is_boolean(options[:auto_load]), do: options[:auto_load], else: not asks?),
      "submitLabel" => text(options[:submit_label], submit_label(type)),
      "discovery" => discovery
    }
  end

  defp submit_label(type) when type in ["table", "log"], do: "Load"
  defp submit_label(type) when type in ["stats", "chart", "detail"], do: "Fetch"
  defp submit_label("form"), do: "Submit"
  defp submit_label("action"), do: "Run Action"
  defp submit_label("import"), do: "Import CSV"
  defp submit_label("custom"), do: "Execute"

  defp blank?(value), do: text(value, "") == ""

  defp text(nil, default), do: default

  defp text(value, default) do
    case value |> to_string() |> String.trim() do
      "" -> default
      text -> text
    end
  end

  # The first line of the comment right above a function and its attributes
  defp comment_above(meta) do
    with {:ok, source} <- File.read(to_string(meta.file)) do
      source
      |> String.split("\n")
      |> Enum.take(max(0, meta.line - 1))
      |> Enum.reverse()
      |> Enum.take_while(&(String.trim(&1) not in ["", "end"]))
      |> Enum.filter(&(&1 =~ ~r/\A\s*#(?!!)/))
      |> List.last("")
      |> String.replace(~r/\A[\s#]+/, "")
    else
      _ -> ""
    end
  end

  defp defined_in(project, handler) do
    {:module, module} = Function.info(handler, :module)
    source = if Code.ensure_loaded?(module) and function_exported?(module, :module_info, 1), do: module.module_info(:compile)[:source]

    cond do
      source != nil and Project.inside?(project, to_string(source)) -> Project.display(project, to_string(source))
      project.bootstrap -> Project.display(project, to_string(project.bootstrap))
      true -> ""
    end
  end

  # --- Forms -----------------------------------------------------------------------------------------------------------

  defp placeholders(nil), do: []
  defp placeholders(path), do: ~r/\{([A-Za-z_][A-Za-z0-9_]*)\}/ |> Regex.scan(path, capture: :all_but_first) |> List.flatten()

  @doc "Whether an argument is the request, which no form asks for."
  def request?(param), do: to_string(param.type) in ["Request", "Lyn.Http.Request", "Elixir.Lyn.Http.Request"]
  defp upload?(param), do: to_string(param.type) in ["UploadedFile", "Lyn.Http.UploadedFile", "Elixir.Lyn.Http.UploadedFile"]

  # A field for each argument, and what `fields:` says about it
  defp params(meta, fields, path, method) do
    described = fields |> named() |> Map.new()
    in_path = placeholders(path)

    for param <- meta.params || [], not request?(param) do
      name = to_string(param.name)

      source =
        cond do
          path == nil -> "arg"
          name in in_path -> "path"
          upload?(param) -> "file"
          method in ["POST", "PUT", "PATCH"] -> "body"
          true -> "query"
        end

      # Without a type anything goes, also nothing; for the form it is a field like any other
      nullable? = param.nullable == true and param.type != nil

      describe(name, described[name] || %{}, %{
        type: value_type(param.type),
        input: if(upload?(param), do: "file"),
        source: source,
        nullable: nullable?,
        required: not param.optional and not nullable?,
        default: param.default
      })
    end
  end

  # A registered function doesn't say what it takes: `fields:` does, or `params:` with a "type" and an "input" for each
  defp registered_params(options) do
    params = for param <- List.wrap(options[:params]), do: {to_string(option(param, :name)), Map.put(Map.new(param), :type, option(param, :input)), option(param, :type)}
    fields = for {name, field} <- named(options[:fields]), do: {name, field, if(option(field, :type) == "number", do: "float", else: option(field, :value_type))}

    for {name, field, type} <- if(params == [], do: fields, else: params) do
      describe(name, field, %{type: value_type(type || "string"), input: nil, source: "arg", nullable: false, required: false, default: nil})
    end
  end

  defp describe(name, field, base) do
    options = choices(option(field, :options))

    %{
      "name" => name,
      "label" => text(option(field, :label), Helpers.humanize(name)),
      "valueType" => base.type,
      "input" => text(option(field, :type), if(options != [], do: "select", else: base.input || input_for(name, base.type))) |> String.downcase(),
      "source" => base.source,
      "required" => if(is_boolean(option(field, :required)), do: option(field, :required), else: base.required),
      "nullable" => base.nullable,
      "default" => option(field, :default, base.default),
      "placeholder" => text(option(field, :placeholder), ""),
      "help" => text(option(field, :help), ""),
      "options" => options,
      "min" => option(field, :min),
      "max" => option(field, :max),
      "step" => option(field, :step) || %{"int" => "1", "float" => "any"}[base.type],
      "rows" => if(is_integer(option(field, :rows)), do: option(field, :rows), else: 3)
    }
  end

  # The page's names for types: it turns what is typed into a field into one of these
  defp value_type(type) do
    case type |> to_string() |> String.downcase() do
      t when t in ["int", "integer"] -> "int"
      t when t in ["float", "number"] -> "float"
      t when t in ["bool", "boolean"] -> "bool"
      t when t in ["string", "binary"] -> "string"
      t when t in ["list", "array", "map", "object"] -> "array"
      _ -> "mixed"
    end
  end

  defp input_for(_name, "bool"), do: "checkbox"
  defp input_for(_name, type) when type in ["int", "float"], do: "number"
  defp input_for(_name, "array"), do: "json"

  defp input_for(name, _type) do
    name = String.downcase(name)

    cond do
      name =~ ~r/password|passwd|secret|token/ -> "password"
      name =~ ~r/email/ -> "email"
      name =~ ~r/\Adate\z|_date\z/ -> "date"
      name =~ ~r/\Aurl\z|_url\z|website|endpoint|webhook/ -> "url"
      name =~ ~r/body|content|description|notes|bio|message|reason|sql|json|csv|payload|markdown|html/ -> "textarea"
      true -> "text"
    end
  end

  # ["open", "paid"], %{"open" => "Open"}, or maps with a value and a label
  defp choices(options) when is_list(options) or (is_map(options) and not is_struct(options)) do
    Enum.map(options, fn
      {value, label} -> %{"value" => to_string(value), "label" => to_string(label)}
      %{} = option -> %{"value" => to_string(option(option, :value)), "label" => to_string(option(option, :label) || option(option, :value))}
      value -> %{"value" => to_string(value), "label" => to_string(value)}
    end)
  end

  defp choices(_), do: []

  defp named(fields) when is_list(fields) or is_map(fields), do: for({name, field} <- fields, do: {to_string(name), field})
  defp named(_), do: []

  # Options are maps or keyword lists, with atoms or texts for names
  defp option(options, key, default \\ nil) do
    options = Map.new(options)
    Map.get(options, key, Map.get(options, to_string(key), default))
  end

  # --- Tabs ------------------------------------------------------------------------------------------------------------

  defp groups(items) do
    set = Admin.groups()

    items
    |> Enum.group_by(&String.downcase(&1["group"]))
    |> Enum.map(fn {key, own} ->
      # (without Admin.group, the first item gives the name, and the smallest groupOrder or else its order the place)
      first = hd(own)
      orders = own |> Enum.map(& &1["groupOrder"]) |> Enum.filter(&is_number/1)
      config = set[key] || %{name: first["group"], icon: "", order: Enum.min(orders, fn -> first["order"] end), description: ""}

      %{
        "name" => config.name,
        "slug" => slug(config.name),
        "icon" => config.icon,
        "order" => config.order,
        "description" => config.description,
        "count" => length(own),
        "types" => Enum.frequencies_by(own, & &1["type"])
      }
    end)
    |> Enum.sort_by(&{&1["order"], String.downcase(&1["name"])})
    |> Enum.map_reduce(MapSet.new(@own_slugs), fn group, taken ->
      slug = free(group["slug"], taken, 1)
      {%{group | "slug" => slug}, MapSet.put(taken, slug)}
    end)
    |> elem(0)
  end

  # A tab's address is its own: R&D and R D would both be r-d
  defp free(slug, taken, n) do
    candidate = if n == 1, do: slug, else: "#{slug}-#{n}"
    if candidate in taken, do: free(slug, taken, n + 1), else: candidate
  end

  defp slug(name) do
    case name |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "-") |> String.trim("-") do
      "" -> "general"
      slug -> slug
    end
  end
end
