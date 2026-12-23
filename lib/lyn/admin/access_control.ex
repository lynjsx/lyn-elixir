defmodule Lyn.Admin.AccessControl do
  @moduledoc "The Admin Console's Access Control: `api/rbac` and what is under it, for permission objects, roles, user groups and accounts."

  alias Lyn.{Auth, Db, Permissions}
  alias Lyn.Admin.{Access, SignIn}
  alias Lyn.Db.Query
  alias Lyn.Http.{JsonBody, Request}
  alias Lyn.Runtime.RpcError

  @doc "`{:ok, data}` or `{:error, status, message}`, or `{:method, allowed}` for another method than the action has."
  def call("rbac", %Request{method: "GET"}, _access, project) do
    {:ok,
     %{
       "dbAvailable" => Db.has_connection?(),
       "permissions" => Permissions.discover_in_project(project),
       "roles" => Permissions.list_roles(),
       "groups" => Permissions.list_user_groups(),
       "users" => users()
     }}
  end

  def call("rbac", _req, _access, _project), do: {:method, "GET"}

  def call("rbac/inspect", %Request{method: "GET"} = req, _access, _project) do
    id = req.query |> Map.get("userId") |> trimmed()
    check = req.query |> Map.get("check") |> trimmed()

    if id == "" do
      {:error, 400, "Specify userId"}
    else
      account = Auth.find_account(id)
      info = if account != nil or not Access.users_table?(), do: Permissions.inspect_user(account || %{Auth.id_column() => id})

      if info == nil or (account == nil and info["groups"] == [] and info["roles"] == []) do
        {:error, 404, "No user has the id #{id}"}
      else
        info = if check == "", do: info, else: Map.put(info, "check", %{"key" => check, "allowed" => Permissions.allowed?(check, info["user"])})
        {:ok, Map.update!(info, "user", &SignIn.shown/1)}
      end
    end
  end

  def call("rbac/inspect", _req, _access, _project), do: {:method, "GET"}

  def call("rbac/permissions", %Request{method: "POST"} = req, access, _project) do
    body = JsonBody.of(req, required: true)
    key = JsonBody.text(body, "key")
    options = [label: JsonBody.text(body, "label"), category: JsonBody.text(body, "category"), description: JsonBody.text(body, "description")]

    save(fn ->
      grantable!(access, [key])
      %{"permission" => Permissions.save_custom_permission(key, options)}
    end)
  end

  def call("rbac/permissions", %Request{method: "DELETE"} = req, access, _project) do
    case req |> deleted("key") |> JsonBody.text("key") |> trimmed() do
      "" ->
        {:error, 400, "Permission key is required"}

      key ->
        # (it is taken away from every role that has it)
        grantable!(access, [key])
        {:ok, %{"deleted" => Permissions.delete_custom_permission(key)}}
    end
  end

  def call("rbac/roles", %Request{method: "POST"} = req, access, _project) do
    body = JsonBody.of(req, required: true)
    id = JsonBody.row_id(body)
    permissions = JsonBody.texts(body, "permissions")
    options = [slug: JsonBody.text(body, "slug"), description: JsonBody.text(body, "description"), permissions: permissions]
    name = JsonBody.text(body, "name")

    save(fn ->
      grantable!(access, permissions ++ permissions_of(id && Permissions.get_role(id), "permissions"))
      %{"role" => if(id, do: Permissions.update_role(id, [name: name] ++ options), else: Permissions.create_role(name, options))}
    end)
  end

  def call("rbac/roles", %Request{method: "DELETE"} = req, access, _project) do
    with_id(req, "Role", fn id ->
      grantable!(access, permissions_of(Permissions.get_role(id), "permissions"))
      %{"deleted" => Permissions.delete_role(id)}
    end)
  end

  def call("rbac/groups", %Request{method: "POST"} = req, access, _project) do
    body = JsonBody.of(req, required: true)
    id = JsonBody.row_id(body)
    roles = JsonBody.row_ids(body, "roleIds")
    options = [slug: JsonBody.text(body, "slug"), description: JsonBody.text(body, "description"), role_ids: roles, member_ids: JsonBody.texts(body, "memberIds")]
    name = JsonBody.text(body, "name")

    save(fn ->
      given = for role <- Permissions.list_roles(), role["id"] in roles, permission <- role["permissions"], do: permission
      grantable!(access, given ++ permissions_of(id && Permissions.get_user_group(id), "effectivePermissions"))
      %{"group" => if(id, do: Permissions.update_user_group(id, [name: name] ++ options), else: Permissions.create_user_group(name, options))}
    end)
  end

  def call("rbac/groups", %Request{method: "DELETE"} = req, access, _project) do
    with_id(req, "User group", fn id ->
      grantable!(access, permissions_of(Permissions.get_user_group(id), "effectivePermissions"))
      %{"deleted" => Permissions.delete_user_group(id)}
    end)
  end

  def call(action, _req, _access, _project) when action in ["rbac/permissions", "rbac/roles", "rbac/groups"], do: {:method, "POST, DELETE"}
  def call(_action, _req, _access, _project), do: {:error, 404, "Unknown admin API endpoint"}

  # What Permissions won't have says why in an ArgumentError. What is looked at first (may this account give that?) is as it is
  # until the change is made
  defp save(fun) do
    if Db.has_connection?() do
      try do
        {:ok, Db.transaction(fun)}
      rescue
        e in ArgumentError -> {:error, 422, Exception.message(e)}
      end
    else
      {:error, 422, "Connect a database first: roles, user groups and permission objects are saved there."}
    end
  end

  defp with_id(req, what, fun) do
    case req |> deleted("id") |> JsonBody.row_id() do
      nil -> {:error, 400, "#{what} id is required"}
      id -> if Db.has_connection?(), do: save(fn -> fun.(id) end), else: {:ok, fun.(id)}
    end
  end

  # What to delete is in the body, or in the query when there is none
  defp deleted(req, key) do
    if String.trim(req.body) == "", do: %JsonBody{fields: %{key => Map.get(req.query, key)}}, else: JsonBody.of(req)
  end

  defp permissions_of(nil, _field), do: []
  defp permissions_of(row, field), do: row[field]

  defp grantable!(access, permissions) do
    case Access.not_held(access, permissions) do
      nil -> :ok
      permission -> raise RpcError.new("This needs the '#{permission}' permission, which your account doesn't have.", 403)
    end
  end

  defp trimmed(text) when is_binary(text), do: String.trim(text)
  defp trimmed(_), do: ""

  # The first 200 accounts, by id
  defp users do
    if Access.users_table?() do
      id = Auth.id_column()

      for row <- Db.table(Auth.table_name()) |> Query.order_by(id, "ASC") |> Query.limit(200) |> Query.get() do
        shown = SignIn.shown(row)
        %{"id" => to_string(row[id]), "name" => shown["name"] || "##{row[id]}", "email" => shown["email"] || "", "role" => shown["role"] || ""}
      end
    else
      []
    end
  end
end
