defmodule Lyn.Cli.UiScaffold do
  @moduledoc """
  Writes a page that lists, searches, sorts, creates, edits and deletes the rows of a table (`lynx make:crud`, and Studio's
  CRUD generator).

  The table is one that is there, whatever it is called and with the columns it has, or that of a new thing: `Product` is
  in `products`, and gets a migration when there is no such table yet. A page that wouldn't compile in the project, or whose
  address another page has, isn't kept.
  """

  alias Lyn.{Db, Project}
  alias Lyn.Compiler.SourceFile
  alias Lyn.Db.Schema
  alias Lyn.Dev.Tables
  alias Lyn.Ui.UiKit

  # The longest name of a table or column (it is in the page dozens of times), and the most fields of a page
  @max_name 128
  @max_fields 200
  @types ~w(string text int integer float number bool boolean email)

  @doc """
  Reads `"title:string, price:float, notes:text:nullable"` into `[%{"name", "type", "label", "required"}]`. Without a type a
  field is a `string`. Raises an ArgumentError for a type that isn't known, and for a name that a column can't have.
  """
  def parse_fields(spec) when spec in [nil, ""], do: []

  def parse_fields(spec) when is_binary(spec) do
    fields =
      for part <- String.split(spec, ","), String.trim(part) != "", [name | more] = part |> String.split(":") |> Enum.map(&String.trim/1), name != "id" do
        type = more |> Enum.at(0, "string") |> String.downcase()
        ending = more |> Enum.at(1, "required") |> String.downcase()

        cond do
          not plain?(name) -> raise ArgumentError, "A field's name has letters, digits and underscores, not #{inspect(String.replace_invalid(name))}"
          type not in @types -> raise ArgumentError, "Unknown type #{inspect(String.replace_invalid(type))} for the field #{name}: there are #{Enum.join(@types, ", ")}"
          ending not in ["required", "nullable"] or length(more) > 2 -> raise ArgumentError, "A field is written name:type or name:type:nullable, not #{inspect(String.replace_invalid(String.trim(part)))}"
          true -> field(name, type, ending == "required")
        end
      end

    names = Enum.map(fields, &String.downcase(&1["name"]))
    if twice = List.first(names -- Enum.uniq(names)), do: raise(ArgumentError, "The field #{twice} is there twice")
    fields
  end

  @doc """
  Writes the page and gives `%{"path", "component", "table", "route", "mode", "fields", "migration", "there", "ability"}`:
  `"migration"` is nil when the table is there or has one, `"there"` says whether the table is there, and `"ability"` who may
  open the page: "" for people who are signed in, "admin", or nil for everybody. `model` is a model's module, a table or the
  name of a new thing. Options: `fields:` (text, as in `parse_fields/1`), `virtual: true` for a list that scrolls instead of
  pages, `auth: true` for people who are signed in, `force: true`. A page over the table of the accounts is for people with the
  permission `admin`, unless `public: true` is given.
  """
  def generate_crud(model, %Project{} = project, opts \\ []) do
    given = parse_fields(Keyword.get(opts, :fields))

    for name <- [model | Enum.map(given, & &1["name"])], String.length(name) > @max_name do
      raise ArgumentError, "A name is #{String.length(name)} characters long: #{@max_name} is the most"
    end

    if length(given) > @max_fields, do: raise(ArgumentError, "A page for #{length(given)} fields: #{@max_fields} is the most")

    {singular, plural, table, columns} = names(String.trim(model))
    {folder, namespace} = Project.pages_target(project)
    path = SourceFile.target(folder, Macro.underscore(plural), project.extension)
    force = Keyword.get(opts, :force, false)
    virtual = Keyword.get(opts, :virtual, false)
    if File.exists?(path) and not force, do: raise(ArgumentError, "CRUD page already exists: #{path} (pass force to overwrite)")

    # Its columns aren't known, and a guess would be a page that fails
    if given == [] and columns == nil and Db.has_connection?() and model_module(String.trim(model)) == nil and migration?(project, table) do
      raise ArgumentError, "The table '#{table}' isn't there yet, and a migration that makes it is: run `lynx migrate` first, or name the page's fields with --fields"
    end

    {fields, kept} = fields(model, given, columns)

    if fields == [] do
      raise ArgumentError, "The columns of '#{table}' hold secrets or rights by their names (#{Enum.map_join(kept, ", ", &elem(&1, 0))}): name the ones the page shows with --fields"
    end

    created = for %{"name" => name} <- given, columns == nil, String.downcase(name) in ["created_at", "updated_at"], do: name
    if created != [], do: raise(ArgumentError, "#{hd(created)} is in every table that gets a migration here: leave it out of the fields")

    ability =
      cond do
        Keyword.get(opts, :public, false) -> nil
        table in ["users", Lyn.Auth.table_name()] -> "admin"
        Keyword.get(opts, :auth, false) -> ""
        true -> nil
      end

    source =
      page(%{
        component: plural,
        one: Macro.underscore(singular),
        many: Macro.underscore(plural),
        title: words(plural),
        table: table,
        fields: fields,
        kept: kept,
        # A table whose ids don't count up by themselves gets new ones from here
        text_id: columns != nil and not counts_up?(columns),
        virtual: virtual,
        auth: if(ability, do: String.trim("@auth " <> if(ability == "", do: "", else: inspect(ability))) <> "\n", else: "")
      })

    migration = if columns == nil, do: migration(project, table, fields)

    route =
      try do
        write(project, path, source, force, "#{namespace}.#{plural}")
      rescue
        e ->
          if migration, do: File.rm(migration)
          reraise e, __STACKTRACE__
      end

    %{
      "path" => path,
      "component" => "#{namespace}.#{plural}",
      "table" => table,
      "route" => route,
      "mode" => if(virtual, do: "virtual", else: "paginated"),
      "fields" => fields,
      "migration" => migration,
      "there" => columns != nil,
      "ability" => ability
    }
  end

  # For a table that isn't there. One that waits to be run is enough
  defp migration(project, table, fields) do
    if not migration?(project, table), do: Lyn.Cli.AppScaffold.create_migration("create_#{table}_table", project.migrations_dir, fields, table)
  end

  defp migration?(project, table) do
    with {:ok, files} <- File.ls(project.migrations_dir), do: Enum.any?(files, &(&1 =~ ~r/_create_#{table}_table\.(?:exs|sql)\z/)), else: (_ -> false)
  end

  # --- What the page is about -------------------------------------------------------------------------------------------

  # What one row and several are called (as a component), the table, and its columns when it is there
  defp names(name) do
    tables = if Db.has_connection?(), do: Schema.tables(), else: []
    module = model_module(name)

    {singular, plural, table} =
      cond do
        module != nil ->
          singular = name |> String.split(".") |> List.last() |> studly()
          {singular, pluralize(singular), module.__lyn_model_meta__().table}

        # A table: whatever it is called, singular or plural, it is the one to use
        name in tables ->
          {name |> studly() |> singularize(), studly(name), name}

        not Regex.match?(~r/\A[A-Za-z]\w*(?:\.[A-Za-z]\w*)*\z/, name) ->
          raise ArgumentError, "Invalid model name: #{name |> String.replace_invalid() |> inspect()}. It has letters, digits and underscores, like Product"

        true ->
          singular = name |> String.split(".") |> List.last() |> studly()
          plural = pluralize(singular)
          guesses = [Macro.underscore(plural), Lyn.Db.Model.pluralize_snake(singular), Macro.underscore(singular)]
          # ("Person" with a table person, not persons)
          {singular, plural, Enum.find(guesses, hd(guesses), &(&1 in tables))}
      end

    if not Regex.match?(~r/\A[A-Z]/, singular), do: raise(ArgumentError, "Invalid model name: #{inspect(name)}")

    if not plain?(table) do
      raise ArgumentError, "The generator can't write a page for the table #{inspect(table)}: its name may only have letters, digits and underscores"
    end

    columns = if table in tables, do: Tables.columns(table)

    if columns != nil and not Enum.any?(columns, &(&1["name"] == "id")) do
      raise ArgumentError, "The table '#{table}' has no id column, which a CRUD page finds its rows by"
    end

    {singular, plural, table, columns}
  end

  # A model's module that is loaded. (The name is never made an atom that isn't there)
  defp model_module(name) do
    module = String.to_existing_atom("Elixir." <> String.replace_prefix(name, "Elixir.", ""))
    if Code.ensure_loaded?(module) and function_exported?(module, :__lyn_model_meta__, 0), do: module
  rescue
    ArgumentError -> nil
  end

  # The page's fields, and the columns it leaves out as {name, whether a new row needs it}
  defp fields(_model, [_ | _] = given, _columns), do: {given, []}

  defp fields(model, [], columns) do
    meta = with module when module != nil <- model_module(String.trim(model)), do: module.__lyn_model_meta__(), else: (_ -> %{fillable: [], hidden: [], casts: %{}})
    fillable = for name <- meta.fillable, name not in meta.hidden, plain?(name), not kept_off?(name), do: field(name, cast_type(meta.casts[name]), true)

    kept =
      for column <- columns || [], not column["pk"], kept_off?(column["name"]),
          do: {column["name"], not column["nullable"] and column["default"] == nil}

    from_table =
      for column <- columns || [],
          name = column["name"],
          name not in ["id", "created_at", "updated_at", "deleted_at" | meta.hidden] and not column["pk"] and plain?(name) and not kept_off?(name),
          do: field(name, column_type(column["type"]), not column["nullable"] and column["default"] == nil)

    cond do
      fillable != [] -> {fillable, kept}
      from_table != [] or kept != [] -> {from_table, kept}
      true -> {[field("name", "string", true), field("status", "string", false)], []}
    end
  end

  # Whether a page made from a table or model leaves this column out: it holds a secret by its name (a password's hash, a
  # token; the names Studio masks), or decides who may do what, which a form mustn't change. --fields can name it.
  defp kept_off?(name) do
    Lyn.Dev.Redact.sensitive?(name) or
      name =~ ~r/(?:\A|_)(?:salt|otp)(?:_|\z)|\Aroles?\z|\Ais_(?:admin|staff|superuser)\z|\Aadmin\z|permissions?\z/i
  end

  # A comment that names them. (A name can hold anything, so only what is safe in a comment is written)
  defp left_out(%{kept: []}), do: ""

  defp left_out(p) do
    names = Enum.map_join(p.kept, ", ", fn {name, needed} -> String.replace(name, ~r/[^A-Za-z0-9_ ]+/, "_") <> if(needed, do: " (can't be empty)", else: "") end)

    "  # Left out, as they hold secrets or rights: #{names}.\n" <>
      if(Enum.any?(p.kept, &elem(&1, 1)), do: "  # A new row needs a value for what can't be empty: set it in save_#{p.one}.\n", else: "")
  end

  defp field(name, type, required), do: %{"name" => name, "type" => type, "label" => words(name), "required" => required}

  # Whether code can name the table or column: queries take plain names only
  defp plain?(name), do: Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, name)

  defp cast_type(cast), do: if(to_string(cast) in @types, do: to_string(cast), else: "string")

  defp column_type(sql) do
    sql = String.downcase(sql)

    cond do
      String.contains?(sql, "int") -> "int"
      sql =~ ~r/real|float|double|dec|numeric/ -> "float"
      String.contains?(sql, "bool") -> "bool"
      true -> "string"
    end
  end

  # INTEGER PRIMARY KEY: the database gives a new row the next number
  defp counts_up?(columns) do
    id = Enum.find(columns, &(&1["name"] == "id"))
    id["pk"] and String.upcase(id["type"]) == "INTEGER" and Enum.count(columns, & &1["pk"]) == 1
  end

  # "order-items" and "order_items" are OrderItems
  defp studly(name), do: name |> String.split(~r/[^A-Za-z0-9]+/, trim: true) |> Enum.map_join(&(String.upcase(String.first(&1)) <> String.slice(&1, 1..-1//1)))

  defp words(name), do: name |> Macro.underscore() |> String.split("_", trim: true) |> Enum.map_join(" ", &String.capitalize/1)

  defp singularize(word) do
    cond do
      word =~ ~r/[^aeiou]ies\z/i -> String.slice(word, 0..-4//1) <> "y"
      word =~ ~r/(?:ss|sh|ch|x|z)es\z/i -> String.slice(word, 0..-3//1)
      word =~ ~r/(?:ss|us|is|news|series)\z/i -> word
      true -> String.replace(word, ~r/s\z/i, "")
    end
  end

  defp pluralize(word) do
    cond do
      word =~ ~r/[^aeiou]y\z/i -> String.slice(word, 0..-2//1) <> "ies"
      word =~ ~r/(?:ss|sh|ch|x|z)\z/i -> word <> "es"
      word =~ ~r/s\z/i -> word
      true -> word <> "s"
    end
  end

  # --- Writing it -------------------------------------------------------------------------------------------------------

  # Gives the page's address. What was there before comes back when the page can't stay
  defp write(project, path, source, force, component) do
    UiKit.check!(source, Path.basename(path), path, project)
    before = if force, do: File.read(path)
    UiKit.write_new(path, source, force)
    result = Project.refresh(project)

    case problem(result, path, component) do
      nil ->
        Enum.find_value(result.route_table.pages, &if(&1.component.fqn == component, do: &1.path))

      why ->
        with {:ok, old} <- before, do: File.write!(path, old), else: (_ -> File.rm(path))
        Project.refresh(project)
        raise ArgumentError, "The page would not work here, so it was not kept: #{why}"
    end
  end

  defp problem(result, path, component) do
    pages = result.route_table.pages
    route = Enum.find_value(pages, &if(&1.component.fqn == component, do: &1.path))
    other = Enum.find(pages, &(&1.path == route and &1.component.fqn != component))
    twin = Enum.find(result.units, fn unit -> unit.file != path and Enum.any?(unit.components, &(&1.fqn == component)) end)

    cond do
      error = Enum.find(result.errors, &(&1.file == path)) -> error.message
      twin != nil -> "#{Path.basename(twin.file)} has a component <#{component |> String.split(".") |> List.last()}> already"
      other != nil -> "#{other.component.fqn} has the address #{route} already"
      true -> nil
    end
  end

  # --- The page ---------------------------------------------------------------------------------------------------------

  defp page(p) do
    per_page = if p.virtual, do: 1000, else: 15
    columns = Enum.map(p.fields, & &1["name"])

    """
    #{p.auth}def list_#{p.many}(search :: string \\\\ "", sort_by :: string \\\\ "id", sort_dir :: string \\\\ "DESC", page :: integer \\\\ 1) do
      columns = #{inspect(columns, limit: :infinity)}
      sort_by = if sort_by in columns, do: sort_by, else: "id"
      sort_dir = if String.upcase(sort_dir) == "ASC", do: "ASC", else: "DESC"
      needle = String.trim(search)
      query = db("#{p.table}")

      query =
        if needle == "" do
          query
        else
          Query.where(query, fn q -> Enum.reduce(columns, q, &Query.or_where(&2, &1, "LIKE", "%" <> needle <> "%")) end)
        end

      # (only what the page shows goes to the browser)
      found = query |> Query.select(["id" | columns]) |> Query.order_by(sort_by, sort_dir) |> Query.paginate(#{per_page}, page)

      # (a browser rounds whole numbers beyond 9007199254740991: they go as text)
      exact = fn value -> if is_integer(value) and abs(value) > 9_007_199_254_740_991, do: Integer.to_string(value), else: value end
      %{found | "items" => Enum.map(found["items"], fn row -> Map.new(row, fn {name, value} -> {name, exact.(value)} end) end)}
    end

    #{p.auth}@rate_limit max: 60, decay: 60
    def save_#{p.one}(input :: map) do
      # An empty field of the form is a missing value
      input = Map.new(input, fn {name, value} -> {name, if(value == "", do: nil, else: value)} end)

      clean =
        validate!(input, %{
    #{Enum.map_join(p.fields, ",\n", &"      #{inspect(&1["name"])} => #{inspect(rules(&1))}")}
        })

      case input["id"] do
        nil ->
          if #{insert(p)} == 0, do: raise(Lyn.Runtime.RpcError.new("The table didn't take this row", 422))

        id ->
          row = db("#{p.table}") |> Query.where("id", #{id(p)})
          if Query.update(row, clean) == 0 and not Query.exists?(row), do: raise(Lyn.Runtime.RpcError.new("This row isn't there any more", 404))
      end

      true
    end

    #{p.auth}@rate_limit max: 30, decay: 60
    def delete_#{p.one}(id :: any) do
      (db("#{p.table}") |> Query.where("id", #{id(p)}) |> Query.delete()) > 0
    end

    #{p.auth}def #{p.component}() do
      Page.title("#{p.title}")

    #{left_out(p)}  columns = [
    #{Enum.map_join(p.fields, ",\n", &"    %{\"key\" => #{inspect(&1["name"])}, \"label\" => #{inspect(&1["label"])}, \"type\" => #{inspect(input_type(&1))}}")}
      ]

      data = state(list_#{p.many}())
      search = state("")
      sort_by = state("id")
      sort_dir = state("DESC")
      editing = state(false)
      draft = state(%{})
      error = state("")
    #{if p.virtual, do: "  top = state(0)\n", else: ""}
      <main style="max-width:1040px;margin:32px auto;padding:0 16px;font:14px/1.5 ui-sans-serif,system-ui,sans-serif">
        <section style="border:1px solid #e2e8f0;border-radius:10px;overflow:hidden;background:#fff;color:#0f172a">
          <div style="display:flex;align-items:center;justify-content:space-between;gap:12px;flex-wrap:wrap;padding:14px 16px;border-bottom:1px solid #e2e8f0;background:#f8fafc">
            <h1 style="margin:0;font-size:18px">#{p.title}</h1>
            <div style="display:flex;gap:8px;align-items:center;flex-wrap:wrap">
              <input type="search" value={search} placeholder="Search..." style="#{input_style()};min-width:200px" onInput={fn e ->
                search = e.target.value
                data = list_#{p.many}(search, sort_by, sort_dir, 1)
              end} />
              <button style="#{main_button()}" onClick={fn ->
                draft = %{}
                error = ""
                editing = true
              end}>New</button>
            </div>
          </div>

          {if editing do
            <form style="padding:14px 16px;border-bottom:1px solid #e2e8f0;background:#f0fdf4" onSubmit={fn e ->
              e.preventDefault()
              try do
                save_#{p.one}(draft)
                data = list_#{p.many}(search, sort_by, sort_dir, data["page"])
                editing = false
              rescue
                problem -> error = Exception.message(problem)
              end
            end}>
              {if error != "", do: <p role="alert" style="color:#dc2626;margin:0 0 8px;font-size:13px">{error}</p>, else: nil}
              <div style="display:grid;grid-template-columns:repeat(auto-fit,minmax(180px,1fr));gap:10px;margin-bottom:12px">
                {Enum.map(columns, fn c ->
                  <label key={c["key"]} style="display:flex;flex-direction:column;gap:4px;font-size:12px;color:#334155">
                    <span>{c["label"]}</span>
                    {if c["type"] == "checkbox" do
                      <input type="checkbox" checked={draft[c["key"]] in [true, 1]} onChange={fn e -> draft = Map.put(draft, c["key"], e.target.checked) end} />
                    else
                      <input type={c["type"]} step="any" value={draft[c["key"]]} style="#{input_style()}" onInput={fn e -> draft = Map.put(draft, c["key"], e.target.value) end} />
                    end}
                  </label>
                end)}
              </div>
              <div style="display:flex;gap:8px">
                <button type="submit" style="#{main_button()}">Save</button>
                <button type="button" style="#{button()}" onClick={fn -> editing = false end}>Cancel</button>
              </div>
            </form>
          else
            if error != "", do: <p role="alert" style="color:#dc2626;margin:0;padding:10px 16px;font-size:13px">{error}</p>, else: nil
          end}

    #{if p.virtual, do: scrolling(p), else: paged(p)}
        </section>
      </main>
    end
    """
  end

  # (a large id comes back as the text it was sent as)
  defp id(%{text_id: true}), do: "id"
  defp id(_), do: ~s|if(is_binary(id) and id =~ ~r/\\A-?\\d{1,19}\\z/, do: String.to_integer(id), else: id)|

  defp insert(%{text_id: false} = p), do: ~s|db("#{p.table}") \|> Query.insert(clean)|
  # Ids that sort by when they were made
  defp insert(p), do: ~s|db("#{p.table}") \|> Query.insert(Map.put(clean, "id", "\#{System.os_time(:microsecond)}-\#{Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)}"))|

  defp paged(p) do
    """
          <div style="overflow-x:auto">
            <table style="width:100%;border-collapse:collapse;font-size:13px">
              <thead>
                <tr style="background:#f8fafc;border-bottom:1px solid #e2e8f0">
                  {Enum.map([%{"key" => "id", "label" => "ID"} | columns], fn c ->
                    <th key={c["key"]} style="#{cell()};text-align:left;cursor:pointer;color:#475569" onClick={fn ->
                      sort_dir = if sort_by == c["key"] and sort_dir == "ASC", do: "DESC", else: "ASC"
                      sort_by = c["key"]
                      data = list_#{p.many}(search, sort_by, sort_dir, 1)
                    end}>{c["label"]}{if sort_by == c["key"], do: (if sort_dir == "ASC", do: " ▲", else: " ▼"), else: ""}</th>
                  end)}
                  <th style="#{cell()};text-align:right;color:#475569">Actions</th>
                </tr>
              </thead>
              <tbody>
                {Enum.map(data["items"], fn row ->
                  <tr key={row["id"]} style="border-bottom:1px solid #f1f5f9">
                    <td style="#{cell()};color:#64748b">{row["id"]}</td>
                    {Enum.map(columns, fn c -> <td key={c["key"]} style="#{cell()}">{row[c["key"]]}</td> end)}
                    <td style="#{cell()};text-align:right;white-space:nowrap">
                      #{row_buttons(p, "data[\"page\"]")}
                    </td>
                  </tr>
                end)}
              </tbody>
            </table>
            {if data["total"] == 0, do: <p style="padding:24px;margin:0;text-align:center;color:#64748b">Nothing found.</p>, else: nil}
          </div>
          <div style="display:flex;align-items:center;justify-content:space-between;padding:10px 16px;border-top:1px solid #e2e8f0;background:#f8fafc;font-size:13px">
            <span style="color:#64748b">{data["total"]} total</span>
            <div style="display:flex;gap:8px;align-items:center">
              <button style="#{button()}" disabled={data["page"] <= 1} onClick={fn -> data = list_#{p.many}(search, sort_by, sort_dir, data["page"] - 1) end}>Prev</button>
              <span>Page <strong>{data["page"]}</strong> / {data["lastPage"]}</span>
              <button style="#{button()}" disabled={data["page"] >= data["lastPage"]} onClick={fn -> data = list_#{p.many}(search, sort_by, sort_dir, data["page"] + 1) end}>Next</button>
            </div>
          </div>
    """
    |> String.trim_trailing("\n")
  end

  # Only the rows in view are in the page: 42 pixels each, and a few more above and below
  defp scrolling(p) do
    """
          <div style="display:flex;padding:8px 14px;border-bottom:1px solid #e2e8f0;background:#f8fafc;font-weight:600;color:#475569;font-size:13px">
            <div style="width:64px">ID</div>
            {Enum.map(columns, fn c -> <div key={c["key"]} style="flex:1">{c["label"]}</div> end)}
            <div style="width:150px;text-align:right">Actions</div>
          </div>
          <div role="table" aria-rowcount={data["total"]} style="height:420px;overflow-y:auto;position:relative" onScroll={fn e -> top = div(round(e.target.scrollTop), 42) end}>
            <div style={"height:\#{length(data["items"]) * 42}px;position:relative"}>
              <div style={"transform:translateY(\#{max(0, top - 5) * 42}px)"}>
                {Enum.map(Enum.slice(data["items"], max(0, top - 5), 22), fn row ->
                  <div key={row["id"]} role="row" style="height:42px;display:flex;align-items:center;padding:0 14px;border-bottom:1px solid #f1f5f9;font-size:13px">
                    <div role="cell" style="width:64px;color:#64748b;overflow:hidden;text-overflow:ellipsis">{row["id"]}</div>
                    {Enum.map(columns, fn c -> <div key={c["key"]} role="cell" style="flex:1;overflow:hidden;text-overflow:ellipsis;white-space:nowrap">{row[c["key"]]}</div> end)}
                    <div style="width:150px;text-align:right">
                      #{row_buttons(p, "1")}
                    </div>
                  </div>
                end)}
              </div>
            </div>
          </div>
          <div style="padding:10px 16px;border-top:1px solid #e2e8f0;background:#f8fafc;font-size:13px;color:#64748b">{if data["hasMore"], do: "The first \#{length(data["items"])} of \#{data["total"]}: search for the others", else: "\#{data["total"]} total"}</div>
    """
    |> String.trim_trailing("\n")
  end

  defp row_buttons(p, page) do
    ~s|<button style="#{button()};margin-right:6px" onClick={fn -> draft = row; error = ""; editing = true end}>Edit</button>\n| <>
      ~s|                  <button style="#{button()};border-color:#fecdd3;background:#fff1f2;color:#be123c" onClick={fn -> error = if delete_#{p.one}(row["id"]), do: "", else: "This row wasn't deleted: it isn't there any more, or the table keeps it"; data = list_#{p.many}(search, sort_by, sort_dir, #{page}) end}>Delete</button>|
  end

  defp input_style, do: "padding:6px 10px;border:1px solid #cbd5e1;border-radius:6px;font:inherit;background:#fff"
  defp main_button, do: "padding:7px 13px;border:none;border-radius:6px;background:#10b981;color:#fff;font-weight:600;cursor:pointer"
  defp button, do: "padding:5px 10px;border:1px solid #cbd5e1;border-radius:6px;background:#fff;cursor:pointer"
  defp cell, do: "padding:10px 14px"

  defp rules(field) do
    kind =
      case field["type"] do
        int when int in ["int", "integer"] -> "int"
        float when float in ["float", "number"] -> "numeric"
        bool when bool in ["bool", "boolean"] -> "bool"
        "email" -> "email"
        _ -> "string"
      end

    # (an empty checkbox is a "no", not a missing value)
    if(field["required"] and kind != "bool", do: "required|", else: "nullable|") <> kind
  end

  defp input_type(field) do
    case field["type"] do
      number when number in ["int", "integer", "float", "number"] -> "number"
      bool when bool in ["bool", "boolean"] -> "checkbox"
      "email" -> "email"
      _ -> "text"
    end
  end
end
