defmodule Lyn.Permissions do
  @moduledoc """
  Granular RBAC Permission Objects engine with 7 SQL tables, wildcard matching
  (`*`, `prefix.*`, `prefix:*`, `a|b`), in-memory fallback, static `.lynx` project
  discovery, and full Admin Console CRUD + Effective Access Inspector.
  """

  alias Lyn.Auth
  alias Lyn.Db
  alias Lyn.Db.{Query, Schema, Table}
  alias Lyn.State

  @ns :permissions
  @table_permissions "lyn_permission_objects"
  @table_roles "lyn_roles"
  @table_role_permissions "lyn_role_permissions"
  @table_groups "lyn_user_groups"
  @table_group_members "lyn_user_group_members"
  @table_group_roles "lyn_group_roles"
  @table_user_roles "lyn_user_roles"

  def tables do
    [
      @table_permissions,
      @table_roles,
      @table_role_permissions,
      @table_groups,
      @table_group_members,
      @table_group_roles,
      @table_user_roles
    ]
  end

  def ensure_tables(connection \\ "default") do
    Schema.create(
      @table_permissions,
      fn t ->
        t
        |> Table.id()
        |> Table.string("perm_key", 190)
        |> Table.unique_col()
        |> Table.string("label", 190)
        |> Table.default("")
        |> Table.string("category", 120)
        |> Table.default("General")
        |> Table.text("description")
        |> Table.nullable()
        |> Table.boolean("is_custom")
        |> Table.default(true)
        |> Table.timestamps()
      end,
      if_not_exists: true,
      connection: connection
    )

    Schema.create(
      @table_roles,
      fn t ->
        t
        |> Table.id()
        |> Table.string("slug", 120)
        |> Table.unique_col()
        |> Table.string("name", 160)
        |> Table.text("description")
        |> Table.nullable()
        |> Table.boolean("is_system")
        |> Table.default(false)
        |> Table.timestamps()
      end,
      if_not_exists: true,
      connection: connection
    )

    Schema.create(
      @table_role_permissions,
      fn t ->
        t
        |> Table.id()
        |> Table.integer("role_id")
        |> Table.string("permission_key", 190)
        |> Table.unique(["role_id", "permission_key"])
      end,
      if_not_exists: true,
      connection: connection
    )

    Schema.create(
      @table_groups,
      fn t ->
        t
        |> Table.id()
        |> Table.string("slug", 120)
        |> Table.unique_col()
        |> Table.string("name", 160)
        |> Table.text("description")
        |> Table.nullable()
        |> Table.timestamps()
      end,
      if_not_exists: true,
      connection: connection
    )

    Schema.create(
      @table_group_members,
      fn t ->
        t
        |> Table.id()
        |> Table.integer("group_id")
        |> Table.string("user_id", 120)
        |> Table.unique(["group_id", "user_id"])
      end,
      if_not_exists: true,
      connection: connection
    )

    Schema.create(
      @table_group_roles,
      fn t ->
        t
        |> Table.id()
        |> Table.integer("group_id")
        |> Table.integer("role_id")
        |> Table.unique(["group_id", "role_id"])
      end,
      if_not_exists: true,
      connection: connection
    )

    Schema.create(
      @table_user_roles,
      fn t ->
        t
        |> Table.id()
        |> Table.string("user_id", 120)
        |> Table.integer("role_id")
        |> Table.unique(["user_id", "role_id"])
      end,
      if_not_exists: true,
      connection: connection
    )

    :ok
  end

  def has_tables?(connection \\ "default") do
    Db.has_connection?(connection) and
      try do
        tbls = Schema.tables(connection)
        @table_roles in tbls and @table_role_permissions in tbls
      rescue
        _ -> false
      end
  end

  def active? do
    State.get_global(@ns, :granted_override) != nil or
      State.get_global(@ns, :custom_resolver) != nil or
      map_size(defined()) > 0 or
      has_tables?() or
      (case Auth.user() do
         %{"permissions" => perms} when is_list(perms) -> true
         _ -> false
       end)
  end

  def normalize_key(key), do: key |> to_string() |> String.trim() |> String.downcase()

  def split_keys(expr) do
    expr
    |> to_string()
    |> String.split(~r/[|,]+/, trim: true)
    |> Enum.map(&normalize_key/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  def matches?(granted, needed) do
    g = normalize_key(granted)
    n = normalize_key(needed)

    cond do
      g == "" or n == "" -> false
      g == "*" or g == n -> true
      String.ends_with?(g, ".*") -> String.starts_with?(n, String.slice(g, 0..-2//1))
      String.ends_with?(g, ":*") -> String.starts_with?(n, String.slice(g, 0..-2//1))
      true -> false
    end
  end

  def grant(perms) when is_list(perms) do
    normalized = perms |> Enum.map(&normalize_key/1) |> Enum.reject(&(&1 == "")) |> Enum.uniq() |> Enum.sort()
    State.put_global(@ns, :granted_override, normalized)
    clear_cache()
    :ok
  end

  def clear_grant do
    State.delete_global(@ns, :granted_override)
    clear_cache()
    :ok
  end

  def resolve_using(fun) when is_function(fun, 1) do
    State.put_global(@ns, :custom_resolver, fun)
    clear_cache()
    :ok
  end

  def define(key, opts \\ []) do
    k = normalize_key(key)
    if k == "", do: raise(ArgumentError, "Permission key cannot be empty")
    label = Keyword.get(opts, :label, humanize_key(k))
    category = Keyword.get(opts, :group, Keyword.get(opts, :category, infer_category(k)))
    description = Keyword.get(opts, :description, "")
    defs = defined()
    State.put_global(@ns, :defined, Map.put(defs, k, %{"key" => k, "label" => label, "category" => category, "description" => description}))
    :ok
  end

  def defined, do: State.get_global(@ns, :defined, %{})

  def allowed?(permission, user \\ :__current__) do
    needed = split_keys(permission)

    if needed == [] do
      false
    else
      grants = effective_permissions(user)
      Enum.any?(needed, fn n -> Enum.any?(grants, &matches?(&1, n)) end)
    end
  end

  def allowed_all?(permissions, user \\ :__current__) when is_list(permissions) do
    if permissions == [] do
      false
    else
      Enum.all?(permissions, &allowed?(&1, user))
    end
  end

  def effective_permissions(user \\ :__current__) do
    override = State.get_global(@ns, :granted_override)

    cond do
      override != nil and user == :__current__ ->
        override

      true ->
        target = if user == :__current__, do: Auth.user(), else: user

        cond do
          resolver = State.get_global(@ns, :custom_resolver) ->
            resolver.(target) |> List.wrap() |> Enum.map(&normalize_key/1) |> Enum.reject(&(&1 == "")) |> Enum.uniq() |> Enum.sort()

          override != nil ->
            override

          is_nil(target) ->
            []

          true ->
            resolve_for_user(target)
        end
    end
  end

  defp resolve_for_user(user) when is_map(user) do
    uid = Map.get(user, Auth.id_column()) || Map.get(user, "id") || Map.get(user, "sub")
    role_slug = Map.get(user, "role") || ""
    cache_key = "u:#{uid}|r:#{role_slug}"
    cache = State.pget(:lyn_perm_cache, %{})

    case Map.get(cache, cache_key) do
      cached when is_list(cached) and uid != nil ->
        cached

      _ ->
        inline =
          case Map.get(user, "permissions") do
            list when is_list(list) -> Enum.filter(list, &is_binary/1)
            _ -> []
          end

        db_perms =
          if has_tables?() do
            role_ids = user_role_ids(uid, role_slug)

            if role_ids == [] do
              []
            else
              Db.table(@table_role_permissions)
              |> Query.where_in("role_id", role_ids)
              |> Query.pluck("permission_key")
            end
          else
            []
          end

        result =
          (inline ++ db_perms)
          |> Enum.map(&normalize_key/1)
          |> Enum.reject(&(&1 == ""))
          |> Enum.uniq()
          |> Enum.sort()

        if uid != nil do
          State.pput(:lyn_perm_cache, Map.put(cache, cache_key, result))
        end

        result
    end
  end

  defp resolve_for_user(_), do: []

  defp user_role_ids(uid, role_slug) do
    uid_str = if uid != nil, do: to_string(uid), else: nil

    group_role_ids =
      if uid_str do
        gids =
          Db.table(@table_group_members)
          |> Query.where("user_id", uid_str)
          |> Query.pluck("group_id")

        if gids == [] do
          []
        else
          Db.table(@table_group_roles)
          |> Query.where_in("group_id", gids)
          |> Query.pluck("role_id")
        end
      else
        []
      end

    direct_role_ids =
      if uid_str do
        Db.table(@table_user_roles)
        |> Query.where("user_id", uid_str)
        |> Query.pluck("role_id")
      else
        []
      end

    slug_role_ids =
      if is_binary(role_slug) and String.trim(role_slug) != "" do
        Db.table(@table_roles)
        |> Query.where("slug", String.downcase(String.trim(role_slug)))
        |> Query.pluck("id")
      else
        []
      end

    (group_role_ids ++ direct_role_ids ++ slug_role_ids) |> Enum.uniq()
  end

  # --- CRUD for Roles, User Groups, Custom Permission Objects & Discovery
  def save_custom_permission(key, opts \\ []) do
    ensure_tables()
    k = normalize_key(key)
    if k == "", do: raise(ArgumentError, "Permission key cannot be empty")
    label = Keyword.get(opts, :label, humanize_key(k))
    category = Keyword.get(opts, :category, Keyword.get(opts, :group, infer_category(k)))
    description = Keyword.get(opts, :description, "")
    now = utc_now()

    existing = Db.table(@table_permissions) |> Query.where("perm_key", k) |> Query.first()

    if existing do
      Db.table(@table_permissions)
      |> Query.where("id", existing["id"])
      |> Query.update(%{"label" => label, "category" => category, "description" => description, "updated_at" => now})

      existing["id"]
    else
      Db.table(@table_permissions)
      |> Query.insert_get_id(%{
        "perm_key" => k,
        "label" => label,
        "category" => category,
        "description" => description,
        "is_custom" => 1,
        "created_at" => now,
        "updated_at" => now
      })
      |> String.to_integer()
    end
  end

  def delete_custom_permission(key) do
    if has_tables?() do
      k = normalize_key(key)
      Db.table(@table_permissions) |> Query.where("perm_key", k) |> Query.delete()
      Db.table(@table_role_permissions) |> Query.where("permission_key", k) |> Query.delete()
      clear_cache()
    end

    :ok
  end

  def create_role(name, opts \\ []) do
    ensure_tables()
    slug = slugify(Keyword.get(opts, :slug) || name)
    desc = Keyword.get(opts, :description, "")
    perms = Keyword.get(opts, :permissions, [])
    is_system = if Keyword.get(opts, :is_system, false), do: 1, else: 0
    now = utc_now()

    id =
      Db.table(@table_roles)
      |> Query.insert_get_id(%{
        "slug" => slug,
        "name" => name,
        "description" => desc,
        "is_system" => is_system,
        "created_at" => now,
        "updated_at" => now
      })
      |> String.to_integer()

    if perms != [], do: set_role_permissions(id, perms)
    clear_cache()
    get_role(id)
  end

  def update_role(id, opts \\ []) do
    ensure_tables()
    now = utc_now()
    updates = %{"updated_at" => now}
    updates = if Keyword.has_key?(opts, :name), do: Map.put(updates, "name", opts[:name]), else: updates
    updates = if Keyword.has_key?(opts, :slug) and opts[:slug] not in [nil, ""], do: Map.put(updates, "slug", slugify(opts[:slug])), else: updates
    updates = if Keyword.has_key?(opts, :description), do: Map.put(updates, "description", opts[:description]), else: updates
    Db.table(@table_roles) |> Query.where("id", id) |> Query.update(updates)
    if Keyword.has_key?(opts, :permissions), do: set_role_permissions(id, opts[:permissions])
    clear_cache()
    get_role(id)
  end

  def set_role_permissions(role_id, perms) when is_list(perms) do
    ensure_tables()

    Db.transaction(fn ->
      Db.table(@table_role_permissions) |> Query.where("role_id", role_id) |> Query.delete()

      perms
      |> Enum.map(&normalize_key/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()
      |> Enum.each(fn k ->
        Db.table(@table_role_permissions) |> Query.insert(%{"role_id" => role_id, "permission_key" => k})
      end)
    end)

    clear_cache()
    :ok
  end

  def delete_role(id) do
    if has_tables?() do
      Db.transaction(fn ->
        Db.table(@table_role_permissions) |> Query.where("role_id", id) |> Query.delete()
        Db.table(@table_group_roles) |> Query.where("role_id", id) |> Query.delete()
        Db.table(@table_user_roles) |> Query.where("role_id", id) |> Query.delete()
        Db.table(@table_roles) |> Query.where("id", id) |> Query.delete()
      end)

      clear_cache()
    end

    :ok
  end

  def get_role(id) do
    if has_tables?() do
      case Db.table(@table_roles) |> Query.find(id) do
        nil ->
          nil

        r ->
          perms = Db.table(@table_role_permissions) |> Query.where("role_id", r["id"]) |> Query.pluck("permission_key") |> Enum.sort()
          r |> Map.put("permissions", perms) |> Map.put("permissionCount", length(perms))
      end
    else
      nil
    end
  end

  def list_roles do
    if has_tables?() do
      roles = Db.table(@table_roles) |> Query.order_by("name", "ASC") |> Query.get()
      rp = Db.table(@table_role_permissions) |> Query.get() |> Enum.group_by(& &1["role_id"], & &1["permission_key"])

      Enum.map(roles, fn r ->
        perms = Enum.sort(Map.get(rp, r["id"], []))
        r |> Map.put("permissions", perms) |> Map.put("permissionCount", length(perms))
      end)
    else
      []
    end
  end

  def create_user_group(name, opts \\ []) do
    ensure_tables()
    slug = slugify(Keyword.get(opts, :slug) || name)
    desc = Keyword.get(opts, :description, "")
    now = utc_now()

    id =
      Db.table(@table_groups)
      |> Query.insert_get_id(%{
        "slug" => slug,
        "name" => name,
        "description" => desc,
        "created_at" => now,
        "updated_at" => now
      })
      |> String.to_integer()

    if role_ids = Keyword.get(opts, :role_ids), do: set_group_roles(id, role_ids)
    if member_ids = Keyword.get(opts, :member_ids), do: set_group_members(id, member_ids)
    clear_cache()
    get_user_group(id)
  end

  def update_user_group(id, opts \\ []) do
    ensure_tables()
    now = utc_now()
    updates = %{"updated_at" => now}
    updates = if Keyword.has_key?(opts, :name), do: Map.put(updates, "name", opts[:name]), else: updates
    updates = if Keyword.has_key?(opts, :slug) and opts[:slug] not in [nil, ""], do: Map.put(updates, "slug", slugify(opts[:slug])), else: updates
    updates = if Keyword.has_key?(opts, :description), do: Map.put(updates, "description", opts[:description]), else: updates
    Db.table(@table_groups) |> Query.where("id", id) |> Query.update(updates)
    if Keyword.has_key?(opts, :role_ids), do: set_group_roles(id, opts[:role_ids])
    if Keyword.has_key?(opts, :member_ids), do: set_group_members(id, opts[:member_ids])
    clear_cache()
    get_user_group(id)
  end

  def assign_role_to_group(group_id, role_id) do
    ensure_tables()
    exists? = Db.table(@table_group_roles) |> Query.where("group_id", group_id) |> Query.where("role_id", role_id) |> Query.exists?()
    unless exists?, do: Db.table(@table_group_roles) |> Query.insert(%{"group_id" => group_id, "role_id" => role_id})
    clear_cache()
    :ok
  end

  def set_group_roles(group_id, role_ids) when is_list(role_ids) do
    ensure_tables()

    Db.transaction(fn ->
      Db.table(@table_group_roles) |> Query.where("group_id", group_id) |> Query.delete()

      role_ids
      |> Enum.uniq()
      |> Enum.each(fn rid ->
        Db.table(@table_group_roles) |> Query.insert(%{"group_id" => group_id, "role_id" => rid})
      end)
    end)

    clear_cache()
    :ok
  end

  def add_user_to_group(group_id, user_id) do
    ensure_tables()
    uid = to_string(user_id)
    exists? = Db.table(@table_group_members) |> Query.where("group_id", group_id) |> Query.where("user_id", uid) |> Query.exists?()
    unless exists?, do: Db.table(@table_group_members) |> Query.insert(%{"group_id" => group_id, "user_id" => uid})
    clear_cache()
    :ok
  end

  def set_group_members(group_id, member_ids) when is_list(member_ids) do
    ensure_tables()

    Db.transaction(fn ->
      Db.table(@table_group_members) |> Query.where("group_id", group_id) |> Query.delete()

      member_ids
      |> Enum.map(&to_string/1)
      |> Enum.uniq()
      |> Enum.each(fn uid ->
        Db.table(@table_group_members) |> Query.insert(%{"group_id" => group_id, "user_id" => uid})
      end)
    end)

    clear_cache()
    :ok
  end

  def assign_role_to_user(user_id, role_id) do
    ensure_tables()
    uid = to_string(user_id)
    exists? = Db.table(@table_user_roles) |> Query.where("user_id", uid) |> Query.where("role_id", role_id) |> Query.exists?()
    unless exists?, do: Db.table(@table_user_roles) |> Query.insert(%{"user_id" => uid, "role_id" => role_id})
    clear_cache()
    :ok
  end

  def delete_user_group(id) do
    if has_tables?() do
      Db.transaction(fn ->
        Db.table(@table_group_roles) |> Query.where("group_id", id) |> Query.delete()
        Db.table(@table_group_members) |> Query.where("group_id", id) |> Query.delete()
        Db.table(@table_groups) |> Query.where("id", id) |> Query.delete()
      end)

      clear_cache()
    end

    :ok
  end

  def get_user_group(id) do
    if has_tables?() do
      case Db.table(@table_groups) |> Query.find(id) do
        nil -> nil
        g -> hydrate_group(g)
      end
    else
      nil
    end
  end

  def list_user_groups do
    if has_tables?() do
      Db.table(@table_groups) |> Query.order_by("name", "ASC") |> Query.get() |> Enum.map(&hydrate_group/1)
    else
      []
    end
  end

  defp hydrate_group(g) do
    role_ids = Db.table(@table_group_roles) |> Query.where("group_id", g["id"]) |> Query.pluck("role_id")
    member_ids = Db.table(@table_group_members) |> Query.where("group_id", g["id"]) |> Query.pluck("user_id")

    eff_perms =
      if role_ids == [] do
        []
      else
        Db.table(@table_role_permissions) |> Query.where_in("role_id", role_ids) |> Query.pluck("permission_key") |> Enum.uniq() |> Enum.sort()
      end

    g
    |> Map.put("roleIds", role_ids)
    |> Map.put("memberIds", member_ids)
    |> Map.put("effectivePermissions", eff_perms)
  end

  def inspect_user(user_or_id) do
    user_map =
      cond do
        is_map(user_or_id) ->
          Auth.strip_password(user_or_id)

        Db.has_connection?() and Schema.has_table?(Auth.table_name()) ->
          case Db.table(Auth.table_name()) |> Query.find(user_or_id, Auth.id_column()) do
            nil -> %{Auth.id_column() => user_or_id}
            row -> Auth.strip_password(row)
          end

        true ->
          %{Auth.id_column() => user_or_id}
      end

    uid = to_string(Map.get(user_map, Auth.id_column()) || Map.get(user_map, "id") || "")
    role_slug = to_string(Map.get(user_map, "role") || "")

    {groups, roles} =
      if has_tables?() do
        gids = Db.table(@table_group_members) |> Query.where("user_id", uid) |> Query.pluck("group_id")
        gs = if gids == [], do: [], else: Db.table(@table_groups) |> Query.where_in("id", gids) |> Query.get()

        all_roles = list_roles()
        by_id = Map.new(all_roles, &{&1["id"], &1})

        g_roles =
          if gids == [] do
            []
          else
            Db.table(@table_group_roles)
            |> Query.where_in("group_id", gids)
            |> Query.get()
            |> Enum.map(fn gr ->
              case Map.get(by_id, gr["role_id"]) do
                nil -> nil
                r -> Map.put(r, "source", "group:#{gr["group_id"]}")
              end
            end)
            |> Enum.reject(&is_nil/1)
          end

        d_roles =
          Db.table(@table_user_roles)
          |> Query.where("user_id", uid)
          |> Query.pluck("role_id")
          |> Enum.map(fn rid ->
            case Map.get(by_id, rid) do
              nil -> nil
              r -> Map.put(r, "source", "direct")
            end
          end)
          |> Enum.reject(&is_nil/1)

        s_roles =
          if role_slug != "" do
            all_roles
            |> Enum.filter(&(&1["slug"] == String.downcase(role_slug)))
            |> Enum.map(&Map.put(&1, "source", "user.role"))
          else
            []
          end

        {gs, g_roles ++ d_roles ++ s_roles}
      else
        {[], []}
      end

    %{
      "user" => user_map,
      "groups" => groups,
      "roles" => roles,
      "effectivePermissions" => effective_permissions(user_map)
    }
  end

  @doc "Scans project `.lynx` files + `define/2` + DB custom objects to build the Permission Objects catalog."
  def discover_in_project(project) do
    acc = %{}

    # 1. Programmatically defined
    acc =
      Enum.reduce(defined(), acc, fn {k, v}, a ->
        Map.put(a, k, %{
          "key" => k,
          "label" => v["label"],
          "category" => v["category"],
          "description" => v["description"],
          "isCustom" => false,
          "sources" => [%{"kind" => "define", "location" => "bootstrap"}]
        })
      end)

    # 2. Scan .lynx files
    files = if project, do: Lyn.Project.source_files(project), else: []

    acc =
      Enum.reduce(files, acc, fn file, a ->
        case File.read(file) do
          {:ok, src} -> scan_source_permissions(src, file, project && project.root, a)
          _ -> a
        end
      end)

    # 3. DB custom objects
    acc =
      if has_tables?() and Schema.has_table?(@table_permissions) do
        Db.table(@table_permissions)
        |> Query.get()
        |> Enum.reduce(acc, fn row, a ->
          k = normalize_key(row["perm_key"])

          Map.update(
            a,
            k,
            %{
              "key" => k,
              "label" => if(row["label"] in [nil, ""], do: humanize_key(k), else: row["label"]),
              "category" => row["category"] || infer_category(k),
              "description" => row["description"] || "",
              "isCustom" => row["is_custom"] != 0,
              "sources" => [%{"kind" => "custom", "location" => "database"}]
            },
            fn existing ->
              existing
              |> Map.put("label", if(row["label"] not in [nil, ""], do: row["label"], else: existing["label"]))
              |> Map.put("category", row["category"] || existing["category"])
              |> Map.put("description", row["description"] || existing["description"])
              |> Map.put("isCustom", existing["isCustom"] or row["is_custom"] != 0)
            end
          )
        end)
      else
        acc
      end

    acc |> Map.values() |> Enum.sort_by(&{&1["category"], &1["key"]})
  end

  defp scan_source_permissions(src, file, root, acc) do
    rel = if root, do: Path.relative_to(file, root), else: file

    patterns = [
      {~r/<([A-Za-z][A-Za-z0-9_-]*)[^>]*\bpermission\s*=\s*["']([^"']+)["']/, :jsx},
      {~r/\b(?:is_allowed|isAllowed|Permissions\.allowed\?)\s*\(\s*["']([^"']+)["']/, :call},
      {~r/@permission\s+["']([^"']+)["']([^\n]*)/, :attr}
    ]

    Enum.reduce(patterns, acc, fn {re, kind}, a ->
      Regex.scan(re, src, return: :index)
      |> Enum.reduce(a, fn matches, inner ->
        {full_start, _} = hd(matches)
        line = 1 + (binary_part(src, 0, full_start) |> String.split("\n") |> length() |> Kernel.-(1))

        {raw_keys, kind_label, extra_label, extra_group} =
          case {kind, matches} do
            {:jsx, [_, {ts, tl}, {ks, kl}]} ->
              tag = binary_part(src, ts, tl)
              klabel = if String.first(tag) =~ ~r/[A-Z]/, do: "component", else: "jsx"
              {binary_part(src, ks, kl), klabel, nil, nil}

            {:call, [_, {ks, kl}]} ->
              {binary_part(src, ks, kl), "code", nil, nil}

            {:attr, [_, {ks, kl}, {os, ol}]} ->
              opts_str = binary_part(src, os, ol)
              lbl = case Regex.run(~r/label:\s*["']([^"']+)["']/, opts_str) do [_, v] -> v; _ -> nil end
              grp = case Regex.run(~r/group:\s*["']([^"']+)["']/, opts_str) do [_, v] -> v; _ -> nil end
              {binary_part(src, ks, kl), "attribute", lbl, grp}
          end

        Enum.reduce(split_keys(raw_keys), inner, fn k, m ->
          src_ref = %{"kind" => kind_label, "location" => "#{rel}:#{line}"}

          Map.update(
            m,
            k,
            %{
              "key" => k,
              "label" => extra_label || humanize_key(k),
              "category" => extra_group || infer_category(k),
              "description" => "",
              "isCustom" => false,
              "sources" => [src_ref]
            },
            fn ex ->
              ex
              |> Map.put("label", extra_label || ex["label"])
              |> Map.put("category", extra_group || ex["category"])
              |> Map.update("sources", [src_ref], &Enum.uniq(&1 ++ [src_ref]))
            end
          )
        end)
      end)
    end)
  end

  def clear_cache do
    State.pdelete(:lyn_perm_cache)
    :ok
  end

  def reset do
    State.clear_global(@ns)
    clear_cache()
    :ok
  end

  defp infer_category(key) do
    case String.split(key, ~r/[.:]/, parts: 2) do
      [prefix, _] -> String.capitalize(prefix)
      _ -> "General"
    end
  end

  defp humanize_key(key) do
    key
    |> String.replace(~r/[._:-]+/, " ")
    |> String.split()
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  defp slugify(s) do
    s
    |> to_string()
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
    |> case do
      "" -> "role"
      slug -> slug
    end
  end

  defp utc_now, do: DateTime.utc_now() |> Calendar.strftime("%Y-%m-%d %H:%M:%S")
end
