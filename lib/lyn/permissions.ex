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
  require Logger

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

  @doc "Whether the tables are there. Not when the database can't be read: then nobody has a permission through them."
  def has_tables?(connection \\ "default") do
    tables_there?(connection)
  rescue
    e ->
      missing(e)
      false
  end

  # ...and an error when it can't be: a list that is shown mustn't say that nobody has a role
  defp tables_there?(connection \\ "default") do
    Db.has_connection?(connection) and not Db.not_made_yet?(connection) and
      (fn tables -> @table_roles in tables and @table_role_permissions in tables end).(Schema.tables(connection))
  end

  # Who is asking, or nobody while the place that sessions are kept in can't be reached: a page that needs no database is still
  # there then, and what needs a permission isn't
  defp visitor do
    Auth.user()
  rescue
    e in [Db.Error, Auth.Store.Unreachable] ->
      missing(e)
      nil
  end

  # (once a minute, not with every page)
  defp missing(e) do
    now = System.monotonic_time(:second)
    told = State.get_global(@ns, :told_missing)

    if told == nil or now - told >= 60 do
      State.put_global(@ns, :told_missing, now)
      Logger.warning("[lyn] Visitors have no permissions for now, because they can't be read: #{Lyn.Dev.Mask.reason(e)}")
    end
  end

  def active? do
    State.get_global(@ns, :granted_override) != nil or
      State.get_global(@ns, :custom_resolver) != nil or
      map_size(defined()) > 0 or
      has_tables?() or
      (case visitor() do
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
        target = if user == :__current__, do: visitor(), else: user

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
    uid = Auth.id_of(user)
    role_slug = Map.get(user, "role") || ""
    # (and the permissions the user carries: a token may have fewer than the same user's other one)
    cache_key = {uid, role_slug, Map.get(user, "permissions")}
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
        gids = Db.table(@table_group_members) |> Query.where("user_id", uid_str) |> Query.pluck("group_id") |> existing(@table_groups)
        if gids == [], do: [], else: Db.table(@table_group_roles) |> Query.where_in("group_id", gids) |> Query.pluck("role_id")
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

    (group_role_ids ++ direct_role_ids ++ slug_role_ids) |> Enum.uniq() |> existing(@table_roles)
  end

  # Those that there is a row for: what is left of a role or group that is gone gives nobody anything
  defp existing([], _table), do: []
  defp existing(ids, table), do: Db.table(table) |> Query.where_in("id", ids) |> Query.pluck("id")

  # --- Permission objects, roles and user groups: what the Admin Console's Access Control and app/boot.exs change. What
  # isn't allowed is an ArgumentError that says so. -------------------------------------------------------------------

  @doc "Saves a permission object of your own, and gives it: `%{\"key\", \"label\", \"category\", \"description\", \"isCustom\"}`."
  def save_custom_permission(key, opts \\ []) do
    k = normalize_key(key)

    if not Regex.match?(~r/\A(?:\*|[a-z0-9][a-z0-9._:*-]{0,188})\z/, k) do
      raise ArgumentError,
            "Invalid permission key #{inspect(to_string(key))}. Use lowercase letters, numbers, dots, colons, underscores or hyphens (like \"tasks.delete\")."
    end

    ensure_tables()

    fields = %{
      "label" => text(opts[:label], humanize_key(k)),
      "category" => text(opts[:category] || opts[:group], infer_category(k)),
      "description" => text(opts[:description], "")
    }

    once(fn ->
      now = utc_now()

      case Db.table(@table_permissions) |> Query.where("perm_key", k) |> Query.first() do
        nil ->
          row = Map.merge(fields, %{"perm_key" => k, "is_custom" => 1, "created_at" => now, "updated_at" => now})
          Db.table(@table_permissions) |> Query.insert(row)

        %{"id" => id} ->
          Db.table(@table_permissions) |> Query.where("id", id) |> Query.update(Map.put(fields, "updated_at", now))
      end
    end)

    Map.merge(fields, %{"key" => k, "isCustom" => true})
  end

  @doc "Deletes a permission object of your own, and takes it from every role. Whether there was one."
  def delete_custom_permission(key) do
    k = normalize_key(key)

    deleted =
      tables_there?() and k != "" and
        once(fn ->
          Db.table(@table_role_permissions) |> Query.where("permission_key", k) |> Query.delete()
          (Db.table(@table_permissions) |> Query.where("perm_key", k) |> Query.delete()) > 0
        end)

    clear_cache()
    deleted
  end

  @doc "Makes a role. Options: `slug:` (what `role` in the users table says), `description:`, `permissions:`, `is_system:`."
  def create_role(name, opts \\ []) do
    ensure_tables()
    name = required_name(name, "Role")

    id =
      once(fn ->
        slug = free_slug!(@table_roles, "Role", text(opts[:slug], name), nil)
        now = utc_now()

        id =
          Db.table(@table_roles)
          |> Query.insert_get_id(%{
            "slug" => slug,
            "name" => name,
            "description" => text(opts[:description], ""),
            "is_system" => if(opts[:is_system], do: 1, else: 0),
            "created_at" => now,
            "updated_at" => now
          })
          |> String.to_integer()

        replace(@table_role_permissions, "role_id", id, "permission_key", permission_list(opts[:permissions] || []))
        id
      end)

    clear_cache()
    get_role(id)
  end

  @doc "Changes what `opts` names of a role: `name:`, `slug:`, `description:`, `permissions:`."
  def update_role(id, opts \\ []) do
    ensure_tables()

    once(fn ->
      update_named!(@table_roles, "Role", id, opts)
      if Keyword.has_key?(opts, :permissions), do: replace(@table_role_permissions, "role_id", id, "permission_key", permission_list(opts[:permissions]))
    end)

    clear_cache()
    get_role(id)
  end

  def set_role_permissions(role_id, perms) when is_list(perms) do
    ensure_tables()
    once(fn -> replace(@table_role_permissions, "role_id", existing!(@table_roles, "Role", role_id), "permission_key", permission_list(perms)) end)
    clear_cache()
    :ok
  end

  @doc "Deletes a role, and takes it from its groups and users. Whether there was one."
  def delete_role(id) do
    deleted =
      tables_there?() and
        once(fn ->
          for table <- [@table_role_permissions, @table_group_roles, @table_user_roles], do: Db.table(table) |> Query.where("role_id", id) |> Query.delete()
          (Db.table(@table_roles) |> Query.where("id", id) |> Query.delete()) > 0
        end)

    clear_cache()
    deleted
  end

  @doc "A role as `list_roles/0` has it, or nil."
  def get_role(id), do: Enum.find(list_roles(), &(to_string(&1["id"]) == to_string(id)))

  @doc """
  The roles by name, each `%{"id", "slug", "name", "description", "isSystem", "permissions", "permissionCount", "groupIds",
  "groupCount"}`.
  """
  def list_roles do
    if tables_there?() do
      permissions = pairs(@table_role_permissions, "role_id", "permission_key")
      groups = pairs(@table_group_roles, "role_id", "group_id")
      # (not those that a deleted group left behind)
      there = MapSet.new(Db.table(@table_groups) |> Query.pluck("id"))

      for role <- Db.table(@table_roles) |> Query.order_by("name", "ASC") |> Query.get() do
        keys = permission_list(permissions[role["id"]] || [])
        group_ids = (groups[role["id"]] || []) |> Enum.uniq() |> Enum.filter(&(&1 in there))

        %{
          "id" => role["id"],
          "slug" => role["slug"],
          "name" => role["name"],
          "description" => role["description"] || "",
          "isSystem" => role["is_system"] in [1, true],
          "permissions" => keys,
          "permissionCount" => length(keys),
          "groupIds" => group_ids,
          "groupCount" => length(group_ids)
        }
      end
    else
      []
    end
  end

  @doc "Makes a user group. Options: `slug:`, `description:`, `role_ids:`, `member_ids:`."
  def create_user_group(name, opts \\ []) do
    ensure_tables()
    name = required_name(name, "User group")

    id =
      once(fn ->
        slug = free_slug!(@table_groups, "User group", text(opts[:slug], name), nil)
        now = utc_now()
        row = %{"slug" => slug, "name" => name, "description" => text(opts[:description], ""), "created_at" => now, "updated_at" => now}
        id = Db.table(@table_groups) |> Query.insert_get_id(row) |> String.to_integer()
        replace(@table_group_roles, "group_id", id, "role_id", role_list!(opts[:role_ids] || []))
        replace(@table_group_members, "group_id", id, "user_id", member_list(opts[:member_ids] || []))
        id
      end)

    clear_cache()
    get_user_group(id)
  end

  @doc "Changes what `opts` names of a user group: `name:`, `slug:`, `description:`, `role_ids:`, `member_ids:`."
  def update_user_group(id, opts \\ []) do
    ensure_tables()

    once(fn ->
      update_named!(@table_groups, "User group", id, opts)
      if Keyword.has_key?(opts, :role_ids), do: replace(@table_group_roles, "group_id", id, "role_id", role_list!(opts[:role_ids]))
      if Keyword.has_key?(opts, :member_ids), do: replace(@table_group_members, "group_id", id, "user_id", member_list(opts[:member_ids]))
    end)

    clear_cache()
    get_user_group(id)
  end

  def assign_role_to_group(group_id, role_id) do
    add_pair(@table_group_roles, %{"group_id" => group_id, "role_id" => role_id})
  end

  def set_group_roles(group_id, role_ids) when is_list(role_ids) do
    ensure_tables()
    once(fn -> replace(@table_group_roles, "group_id", existing!(@table_groups, "User group", group_id), "role_id", role_list!(role_ids)) end)
    clear_cache()
    :ok
  end

  def add_user_to_group(group_id, user_id) do
    add_pair(@table_group_members, %{"group_id" => group_id, "user_id" => to_string(user_id)})
  end

  def set_group_members(group_id, member_ids) when is_list(member_ids) do
    ensure_tables()
    once(fn -> replace(@table_group_members, "group_id", existing!(@table_groups, "User group", group_id), "user_id", member_list(member_ids)) end)
    clear_cache()
    :ok
  end

  def assign_role_to_user(user_id, role_id) do
    add_pair(@table_user_roles, %{"user_id" => to_string(user_id), "role_id" => role_id})
  end

  @doc "Deletes a user group. Whether there was one."
  def delete_user_group(id) do
    deleted =
      tables_there?() and
        once(fn ->
          for table <- [@table_group_roles, @table_group_members], do: Db.table(table) |> Query.where("group_id", id) |> Query.delete()
          (Db.table(@table_groups) |> Query.where("id", id) |> Query.delete()) > 0
        end)

    clear_cache()
    deleted
  end

  @doc "A user group as `list_user_groups/0` has it, or nil."
  def get_user_group(id), do: Enum.find(list_user_groups(), &(to_string(&1["id"]) == to_string(id)))

  @doc """
  The user groups by name, each `%{"id", "slug", "name", "description", "roleIds", "roles", "memberIds", "memberCount",
  "effectivePermissions"}`.
  """
  def list_user_groups do
    if tables_there?() do
      roles = Map.new(list_roles(), &{&1["id"], &1})
      role_ids = pairs(@table_group_roles, "group_id", "role_id")
      members = pairs(@table_group_members, "group_id", "user_id")

      for group <- Db.table(@table_groups) |> Query.order_by("name", "ASC") |> Query.get() do
        own = for id <- Enum.uniq(role_ids[group["id"]] || []), role = roles[id], do: role
        member_ids = members[group["id"]] |> List.wrap() |> Enum.uniq()

        %{
          "id" => group["id"],
          "slug" => group["slug"],
          "name" => group["name"],
          "description" => group["description"] || "",
          "roleIds" => Enum.map(own, & &1["id"]),
          "roles" => Enum.map(own, &Map.take(&1, ["id", "slug", "name", "permissionCount"])),
          "memberIds" => member_ids,
          "memberCount" => length(member_ids),
          "effectivePermissions" => own |> Enum.flat_map(& &1["permissions"]) |> permission_list()
        }
      end
    else
      []
    end
  end

  @doc """
  What a user may do and why, for a user's map or id: `%{"user", "groups", "roles", "permissions"}`. Each role has
  `"sources"`: `direct assignment`, `group: Desk` or `user.role (admin)`.
  """
  def inspect_user(user) when is_map(user) do
    user = Auth.strip_password(user)
    uid = to_string(Auth.id_of(user))
    column = user |> Map.get("role") |> role_text()
    groups = Enum.filter(list_user_groups(), &(uid != "" and uid in &1["memberIds"]))
    roles = list_roles()

    through =
      for(group <- groups, id <- group["roleIds"], do: {id, "group: " <> group["name"]}) ++
        for(id <- direct_role_ids(uid), do: {id, "direct assignment"}) ++
        for(role <- roles, column != "" and String.downcase(role["slug"]) == column, do: {role["id"], "user.role (#{column})"})

    %{
      "user" => user,
      "groups" => Enum.map(groups, &Map.take(&1, ["id", "slug", "name"])),
      "roles" =>
        for role <- roles, sources = for({id, source} <- through, id == role["id"], do: source), sources != [] do
          role |> Map.take(["id", "slug", "name", "permissions"]) |> Map.put("sources", Enum.uniq(sources))
        end,
      "permissions" => effective_permissions(user)
    }
  end

  def inspect_user(id), do: inspect_user(Auth.find_account(id) || %{Auth.id_column() => id})

  defp role_text(role) when is_binary(role) or is_atom(role), do: role |> to_string() |> String.trim() |> String.downcase()
  defp role_text(_), do: ""

  defp direct_role_ids(uid) do
    if uid != "" and tables_there?(), do: Db.table(@table_user_roles) |> Query.where("user_id", uid) |> Query.pluck("role_id"), else: []
  end

  # One change at a time, whole or not at all: two people who save the same role get one of them, not a mix. What another
  # server put there first shows as a row that is taken.
  defp once(fun) do
    Db.transaction(fun)
  rescue
    e in Db.Error ->
      if e.message =~ ~r/unique|duplicate/i, do: reraise(ArgumentError, [message: "Somebody has just saved the same name. Look again."], __STACKTRACE__), else: reraise(e, __STACKTRACE__)
  end

  defp add_pair(table, pair) do
    ensure_tables()

    once(fn ->
      # (one that isn't there would be given to whatever gets its number later)
      pair =
        Map.new(pair, fn
          {"role_id", id} -> {"role_id", existing!(@table_roles, "Role", id)}
          {"group_id", id} -> {"group_id", existing!(@table_groups, "User group", id)}
          other -> other
        end)

      query = Enum.reduce(pair, Db.table(table), fn {column, value}, query -> Query.where(query, column, value) end)
      if not Query.exists?(query), do: Db.table(table) |> Query.insert(pair)
    end)

    clear_cache()
    :ok
  end

  defp replace(table, owner, id, column, values) do
    Db.table(table) |> Query.where(owner, id) |> Query.delete()
    for value <- values, do: Db.table(table) |> Query.insert(%{owner => id, column => value})
  end

  defp pairs(table, key, value), do: Db.table(table) |> Query.order_by("id", "ASC") |> Query.get() |> Enum.group_by(& &1[key], & &1[value])

  defp update_named!(table, what, id, opts) do
    existing!(table, what, id)
    changes = %{"updated_at" => utc_now()}
    changes = if Keyword.has_key?(opts, :name), do: Map.put(changes, "name", required_name(opts[:name], what)), else: changes
    changes = if text(opts[:slug], "") != "", do: Map.put(changes, "slug", free_slug!(table, what, opts[:slug], id)), else: changes
    changes = if Keyword.has_key?(opts, :description), do: Map.put(changes, "description", text(opts[:description], "")), else: changes
    Db.table(table) |> Query.where("id", id) |> Query.update(changes)
  end

  # The id as the database has it
  defp existing!(table, what, id) do
    case Db.table(table) |> Query.find(id) do
      nil -> raise ArgumentError, "#{what} ##{id} not found."
      row -> row["id"]
    end
  end

  defp role_list!(ids), do: ids |> Enum.map(&existing!(@table_roles, "Role", &1)) |> Enum.uniq()

  defp required_name(name, what) do
    case text(name, "") do
      "" -> raise ArgumentError, "#{what} name is required."
      name -> if String.length(name) > 160, do: raise(ArgumentError, "#{what} name is longer than 160 characters."), else: name
    end
  end

  # `role` in the users table is compared in lower case, and so are slugs
  defp free_slug!(table, what, text, own_id) do
    slug = text |> slugify() |> String.slice(0, 120)
    taken = Db.table(table) |> Query.where("slug", slug) |> Query.first()
    if taken != nil and to_string(taken["id"]) != to_string(own_id), do: raise(ArgumentError, "#{what} slug '#{slug}' already exists.")
    slug
  end

  defp text(nil, default), do: default

  defp text(value, default) do
    case value |> to_string() |> String.trim() do
      "" -> default
      text -> text
    end
  end

  defp permission_list(keys), do: keys |> Enum.map(&normalize_key/1) |> Enum.reject(&(&1 == "")) |> Enum.uniq() |> Enum.sort()
  defp member_list(ids), do: ids |> Enum.map(&(&1 |> to_string() |> String.trim())) |> Enum.reject(&(&1 == "")) |> Enum.uniq()

  # --- The catalog ------------------------------------------------------------------------------------------------------

  @doc """
  Every permission that the project names, and those saved in the database, by category and key: `%{"key", "label",
  "category", "description", "isCustom", "sources"}`.

  A source says where: `kind` is `jsx_tag` (`<div permission="x">`), `jsx_component` (`<Panel permission="x">`),
  `jsx_flow` (`is_allowed("x")` in the markup), `component_body` (anywhere else in a function), `component_attr`
  (`@permission "x"`) or `custom` (defined in code, or saved in the console).
  """
  def discover_in_project(project) do
    from_project = if project, do: from_files(project) ++ from_attributes(project), else: []

    from_code =
      for {key, d} <- defined() do
        {key, %{"kind" => "custom", "tag" => "Permissions.define()"}, d["label"], d["category"], d["description"], false}
      end

    saved =
      if tables_there?() do
        for row <- Db.table(@table_permissions) |> Query.order_by("perm_key", "ASC") |> Query.get() do
          {row["perm_key"], %{"kind" => "custom", "tag" => "Admin Custom"}, row["label"], row["category"], row["description"], row["is_custom"] not in [0, false]}
        end
      else
        []
      end

    (from_project ++ from_code ++ saved)
    |> Enum.reduce(%{}, &catalog/2)
    |> Map.values()
    |> Enum.sort_by(&{String.downcase(&1["category"]), &1["key"]})
  end

  # (in production the files don't change, see Lyn.Project.ready/1)
  defp from_files(project) do
    kept = if Lyn.Project.read_once?(project), do: State.get_global(:project_permissions, project.root)
    found = kept || read_files(project)
    if kept == nil and Lyn.Project.read_once?(project), do: State.put_global(:project_permissions, project.root, found)
    found
  end

  defp read_files(project) do
    for file <- Lyn.Project.source_files(project), {:ok, source} <- [File.read(file)], entry <- named_in(source, Lyn.Project.display(project, file)), do: entry
  end

  # A name or category that somebody chose comes before the one made of the key
  defp catalog({keys, source, label, category, description, custom?}, all) do
    Enum.reduce(split_keys(keys), all, fn key, all ->
      own = %{"label" => humanize_key(key), "category" => infer_category(key), "description" => ""}
      entry = all[key] || Map.merge(own, %{"key" => key, "isCustom" => false, "sources" => []})
      given = %{"label" => label, "category" => category, "description" => description}

      entry =
        for {name, value} <- given, value = text(value, ""), value != "" and entry[name] == own[name], into: entry, do: {name, value}

      Map.put(all, key, %{entry | "isCustom" => entry["isCustom"] or custom?, "sources" => Enum.uniq(entry["sources"] ++ [source])})
    end)
  end

  @in_markup ~r/<([A-Za-z][A-Za-z0-9_.:-]*)\b(?:[^>"'{]|"[^"]*"|'[^']*'|\{(?:[^{}]|\{[^{}]*\})*\})*?\spermission\s*=\s*(?:"([^"]+)"|'([^']+)')/s
  @in_code ~r/(?:\b(is_allowed|isAllowed)|Permissions\.(allowed)\?)\s*\(\s*"([^"]+)"/

  defp named_in(source, file) do
    functions = for [{at, _}, {start, size}] <- Regex.scan(~r/^[ \t]*defp?\s+([A-Za-z_]\w*[?!]?)/m, source, return: :index), do: {at, binary_part(source, start, size)}
    markup = markup_ranges(source)
    where = fn at -> %{"component" => around(functions, at), "file" => file, "line" => line_of(source, at)} end

    tags =
      for [{at, _}, {tag_at, size} | keys] <- Regex.scan(@in_markup, source, return: :index) do
        tag = binary_part(source, tag_at, size)
        kind = if tag =~ ~r/\A[A-Z]/, do: "jsx_component", else: "jsx_tag"
        {last_part(source, keys), Map.merge(where.(at), %{"kind" => kind, "tag" => "<#{tag} permission>"}), nil, nil, nil, false}
      end

    calls =
      for [{at, _} | parts] <- Regex.scan(@in_code, source, return: :index) do
        kind = if Enum.any?(markup, fn {from, to} -> at > from and at < to end), do: "jsx_flow", else: "component_body"
        name = if match?([{-1, 0} | _], parts), do: "Permissions.allowed?()", else: "is_allowed()"
        {last_part(source, parts), Map.merge(where.(at), %{"kind" => kind, "tag" => name}), nil, nil, nil, false}
      end

    tags ++ calls
  end

  defp last_part(source, parts) do
    {at, size} = parts |> Enum.reject(&(&1 == {-1, 0})) |> List.last()
    binary_part(source, at, size)
  end

  # From a line that begins with a tag to the end of its function: a function's markup is the last thing in it
  defp markup_ranges(source) do
    for [{at, size}] <- Regex.scan(~r/^[ \t]*<[A-Za-z>].*?(?=^[ \t]*(?:@|defp?\s)|\z)/ms, source, return: :index), do: {at, at + size}
  end

  defp around(functions, at) do
    case functions |> Enum.take_while(fn {start, _} -> start <= at end) |> List.last() do
      nil -> ""
      {_, name} -> name
    end
  end

  defp line_of(source, at), do: 1 + (source |> binary_part(0, at) |> :binary.matches("\n") |> length())

  defp from_attributes(project) do
    for unit <- Lyn.Project.units(project), function <- unit.components ++ unit.server_functions, permission <- Map.get(function, :permissions, []) do
      source = %{
        "kind" => "component_attr",
        "tag" => "@permission",
        "component" => function.name,
        "file" => Lyn.Project.display(project, to_string(function.file)),
        "line" => function.line
      }

      {permission.key, source, permission[:label], permission[:group], permission[:description], false}
    end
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
    |> String.replace(~r/[^a-z0-9_]+/, "-")
    |> String.trim("-")
    |> case do
      # Letters of another script, else two such roles would have one slug
      "" -> with "" <- s |> to_string() |> String.downcase() |> String.replace(~r/[^\p{L}\p{M}\p{N}_]+/u, "-") |> String.trim("-"), do: "role"
      slug -> slug
    end
  end

  defp utc_now, do: DateTime.utc_now() |> Calendar.strftime("%Y-%m-%d %H:%M:%S")
end
