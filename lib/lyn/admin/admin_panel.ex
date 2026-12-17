defmodule Lyn.Admin do
  @moduledoc """
  Programmatic Application Admin Console registry (`Lyn.Admin.group/4`, `Lyn.Admin.register/3`)
  supporting all 9 typed renderers: `table`, `stats`, `form`, `action`, `log`, `detail`,
  `chart`, `import`, and `custom`.
  """

  alias Lyn.State

  @ns :admin_registry
  @types ~w(table stats form action log detail chart import custom)

  def types, do: @types

  def default_auto_load(type) do
    to_string(type) in ~w(table stats log detail chart)
  end

  def group(name, opts \\ []) when is_binary(name) do
    groups = groups()

    entry = %{
      name: name,
      icon: Keyword.get(opts, :icon, ""),
      order: Keyword.get(opts, :order, 100),
      description: Keyword.get(opts, :description, "")
    }

    State.put_global(@ns, :groups, Map.put(groups, name, entry))
    :ok
  end

  def register(id, handler, opts \\ []) when is_binary(id) and is_function(handler) do
    reg = registered()
    type = Keyword.get(opts, :type, "action") |> to_string()

    entry = %{
      id: "registered:#{id}",
      raw_id: id,
      handler: handler,
      group: Keyword.get(opts, :group, "General"),
      type: if(type in @types, do: type, else: "action"),
      title: Keyword.get(opts, :title, Lyn.Runtime.Helpers.humanize(id)),
      description: Keyword.get(opts, :description, ""),
      icon: Keyword.get(opts, :icon, ""),
      order: Keyword.get(opts, :order, 100),
      group_order: Keyword.get(opts, :group_order),
      ability: Keyword.get(opts, :ability),
      fields: Keyword.get(opts, :fields, []),
      columns: Keyword.get(opts, :columns, []),
      confirm: Keyword.get(opts, :confirm),
      danger: !!Keyword.get(opts, :danger, false),
      auto_load: Keyword.get(opts, :auto_load),
      submit_label: Keyword.get(opts, :submit_label),
      hidden: !!Keyword.get(opts, :hidden, false),
      params: Keyword.get(opts, :params, [])
    }

    State.put_global(@ns, :registered, Map.put(reg, id, entry))
    :ok
  end

  def groups, do: State.get_global(@ns, :groups, %{})
  def registered, do: State.get_global(@ns, :registered, %{})

  def reset do
    State.clear_global(@ns)
    :ok
  end
end

defmodule Lyn.Admin.AdminPanel do
  @moduledoc """
  Production-ready Application Admin Console (`/_lyn/admin`) with exact parity to Lyn PHP:
  - Fail-closed in production unless `guard`, `ability`, `authenticate`, or `LYN_ADMIN_PASSWORD*` is set.
  - Host DNS-rebinding check, `X-Lyn-Admin: 1` + `Sec-Fetch-Site` + `Origin` CSRF checks,
    strict security headers (`X-Frame-Options: DENY`, `CSP: frame-ancestors 'none'`, `no-store`).
  - Built-in rate-limited Login (10/60s per IP, dummy timing hash, session regeneration) +
    Localhost Quick Admin Sign-In (dev loopback only).
  - Auto-discovery of `@admin` endpoints/RPCs, convention `/admin`/`admin_*` routes, and `Lyn.Admin.register/3`.
  - All 9 typed renderers + CSV Import/Export + Tab Docs + 9-guide Documentation dock +
    Full Granular RBAC Console (`#rbac/roles`, `#rbac/groups`, `#rbac/permissions`, `#rbac/inspect`).
  """

  alias Lyn.{Admin, Auth, Db, Permissions, Project}
  alias Lyn.Auth.{RateLimiter, Session}
  alias Lyn.Config.Env
  alias Lyn.Db.{Query, Schema}
  alias Lyn.Dev.Studio
  alias Lyn.Http.{Attributes, Request, Response}
  alias Lyn.Runtime.{Html, RpcError, ServerRegistry}
  alias Lyn.Validation.ValidationError

  @prefix "/_lyn/admin"
  @header "x-lyn-admin"
  @hosts_env "LYN_ADMIN_HOSTS"
  @session_key "_lyn_admin_auth"

  def prefix, do: @prefix

  defstruct project: nil,
            prefix: @prefix,
            title: "Lyn Admin Console",
            guard: nil,
            ability: nil,
            authenticate: nil,
            require_login: nil,
            allow_loopback_dev: false,
            auto_discover: true,
            include_all: false,
            allowed_hosts: [],
            has_studio: false

  def new(%Project{} = project, opts \\ []) do
    %__MODULE__{
      project: project,
      prefix: Keyword.get(opts, :prefix, @prefix) |> String.trim_trailing("/"),
      title: Keyword.get(opts, :title, "Lyn Admin Console"),
      guard: Keyword.get(opts, :guard),
      ability: Keyword.get(opts, :ability),
      authenticate: Keyword.get(opts, :authenticate),
      require_login: Keyword.get(opts, :require_login),
      allow_loopback_dev: !!Keyword.get(opts, :allow_loopback_dev, false),
      auto_discover: Keyword.get(opts, :auto_discover, true),
      include_all: !!Keyword.get(opts, :include_all, false),
      allowed_hosts: Keyword.get(opts, :allowed_hosts, []),
      has_studio: !!Keyword.get(opts, :has_studio, false)
    }
  end

  def has_env_credentials? do
    (Env.raw("LYN_ADMIN_PASSWORD") || "") != "" or (Env.raw("LYN_ADMIN_PASSWORD_HASH") || "") != ""
  end

  def handles?(%__MODULE__{prefix: p}, path) when is_binary(path) do
    path == p or String.starts_with?(path, p <> "/")
  end

  def handle(%__MODULE__{} = panel, %Request{} = req) do
    resp = do_handle(panel, req)
    with_security_headers(resp)
  end

  defp do_handle(%__MODULE__{} = panel, %Request{} = req) do
    if err = host_error(panel, req) do
      Response.json(%{"error" => err}, 403)
    else
      sub = String.replace_prefix(req.path, panel.prefix, "") |> String.trim_leading("/")

      cond do
        sub == "login" and req.method in ["GET", "HEAD"] ->
          render_login(panel, req)

        sub == "api/login" ->
          handle_login(panel, req)

        sub == "api/logout" ->
          handle_logout(req)

        sub == "api/dev-login" ->
          handle_dev_login(panel, req)

        true ->
          case authorize_admin(panel, req) do
            :ok ->
              dispatch_authorized(panel, req, sub)

            :need_login ->
              if String.starts_with?(sub, "api/") or Request.expects_json?(req) do
                Response.json(%{"error" => "Authentication required"}, 401)
              else
                Response.redirect("#{panel.prefix}/login", 302)
              end

            {:forbidden, reason} ->
              if String.starts_with?(sub, "api/") or Request.expects_json?(req) do
                Response.json(%{"error" => reason}, 403)
              else
                render_forbidden(panel, reason)
              end
          end
      end
    end
  end

  defp authorize_admin(%__MODULE__{} = panel, req) do
    unguarded_dev? =
      is_nil(panel.guard) and is_nil(panel.ability) and is_nil(panel.authenticate) and not has_env_credentials?()

    cond do
      unguarded_dev? and Env.is_production?() ->
        {:forbidden, "Admin Console is fail-closed in production without configured authentication"}

      unguarded_dev? and panel.allow_loopback_dev and not Studio.loopback_ip?(req.raw_peer) ->
        {:forbidden, "Unguarded Admin Console is restricted to loopback in development"}

      is_function(panel.guard, 1) ->
        if panel.guard.(req) === true, do: :ok, else: {:forbidden, "Access denied by admin guard"}

      should_require_login?(panel) ->
        admin_user = current_admin_user()

        cond do
          is_nil(admin_user) ->
            :need_login

          panel.ability != nil and not Auth.can?(panel.ability) and not admin_role?(admin_user) ->
            {:forbidden, "Missing required admin ability '#{panel.ability}'"}

          true ->
            :ok
        end

      true ->
        :ok
    end
  end

  defp should_require_login?(%__MODULE__{require_login: flag}) when is_boolean(flag), do: flag

  defp should_require_login?(%__MODULE__{} = panel) do
    panel.ability != nil or panel.authenticate != nil or has_env_credentials?() or
      (Db.has_connection?() and Schema.has_table?(Auth.table_name()))
  end

  defp current_admin_user do
    Session.get(@session_key) || Auth.user()
  end

  defp admin_role?(%{"role" => r}) when is_binary(r) do
    String.downcase(r) in ~w(admin super superadmin super_admin owner)
  end

  defp admin_role?(_), do: false

  defp handle_login(panel, req) do
    with nil <- require_admin_call(req),
         true <- req.method == "POST" || Response.json(%{"error" => "Method not allowed"}, 405, %{"Allow" => "POST"}) do
      case RateLimiter.attempt("lyn_admin_login:#{req.ip}", 10, 60) do
        {:error, retry_after} ->
          Response.json(%{"error" => "Too many login attempts. Retry in #{retry_after}s."}, 429, %{"Retry-After" => Integer.to_string(retry_after)})

        {:ok, _} ->
          body = Request.json(req) || %{}
          identity = to_string(body["identity"] || body["email"] || body["username"] || "") |> String.trim()
          password = to_string(body["password"] || "")

          case verify_credentials(panel, identity, password, req) do
            {:ok, user} ->
              RateLimiter.clear("lyn_admin_login:#{req.ip}")
              Session.regenerate()
              clean = Auth.strip_password(user)
              Session.put(@session_key, clean)

              if Map.has_key?(clean, Auth.id_column()) do
                Session.put("_lyn_auth_id", Map.get(clean, Auth.id_column()))
                Auth.clear_cache()
              end

              if panel.ability != nil and not Auth.can?(panel.ability) and not admin_role?(clean) do
                Session.forget(@session_key)
                Response.json(%{"error" => "Account lacks required admin ability"}, 403)
              else
                Response.json(%{"ok" => true, "user" => clean})
              end

            :error ->
              Response.json(%{"error" => "Invalid credentials"}, 401)
          end
      end
    else
      %Response{} = resp -> resp
    end
  end

  defp verify_credentials(%__MODULE__{authenticate: cb}, identity, password, req) when is_function(cb) do
    res =
      case :erlang.fun_info(cb, :arity) do
        {:arity, 3} -> cb.(identity, password, req)
        {:arity, 2} -> cb.(identity, password)
        _ -> false
      end

    case res do
      true -> {:ok, %{"email" => identity, "name" => identity, "role" => "admin"}}
      %{} = u -> {:ok, u}
      _ -> :error
    end
  end

  defp verify_credentials(_panel, identity, password, _req) do
    cond do
      has_env_credentials?() ->
        expected_id = String.downcase(Env.raw("LYN_ADMIN_EMAIL") || Env.raw("LYN_ADMIN_USER") || "admin")
        id_ok? = byte_size(String.downcase(identity)) == byte_size(expected_id) and :crypto.hash_equals(String.downcase(identity), expected_id)
        pw_hash = Env.raw("LYN_ADMIN_PASSWORD_HASH") || ""
        pw_plain = Env.raw("LYN_ADMIN_PASSWORD") || ""

        pw_ok? =
          cond do
            pw_hash != "" -> Auth.verify(password, pw_hash)
            pw_plain != "" -> byte_size(password) == byte_size(pw_plain) and :crypto.hash_equals(password, pw_plain)
            true -> false
          end

        if id_ok? and pw_ok?, do: {:ok, %{"email" => expected_id, "name" => "Admin", "role" => "admin"}}, else: :error

      Db.has_connection?() and Schema.has_table?(Auth.table_name()) ->
        if Auth.attempt(%{"email" => String.downcase(identity), Auth.password_column() => password}) or
             Auth.attempt(%{"email" => identity, Auth.password_column() => password}) do
          {:ok, Auth.user()}
        else
          :error
        end

      true ->
        :error
    end
  end

  defp handle_logout(req) do
    with nil <- require_admin_call(req) do
      Session.forget(@session_key)
      Auth.logout()
      Response.json(%{"ok" => true})
    end
  end

  defp handle_dev_login(%__MODULE__{allow_loopback_dev: allow?}, req) do
    with nil <- require_admin_call(req) do
      cond do
        not allow? or Env.is_production?() or not Studio.loopback_ip?(req.raw_peer) ->
          Response.json(%{"error" => "Dev quick sign-in is only available on localhost in development"}, 403)

        req.method != "POST" ->
          Response.json(%{"error" => "Method not allowed"}, 405, %{"Allow" => "POST"})

        true ->
          body = Request.json(req) || %{}
          admins = dev_admin_accounts()

          target =
            if body["id"] != nil do
              Enum.find(admins, &(to_string(&1["id"]) == to_string(body["id"])))
            else
              List.first(admins)
            end || %{"id" => 1, "name" => "Local Admin", "email" => "admin@localhost", "role" => "admin"}

          Auth.login(target)
          Session.put(@session_key, Auth.strip_password(target))
          Response.json(%{"ok" => true, "user" => Auth.strip_password(target)})
      end
    end
  end

  defp dev_admin_accounts do
    Auth.impersonatable_accounts(50)
    |> Enum.filter(&admin_role?/1)
  end

  defp dispatch_authorized(panel, _req, "") do
    html =
      Studio.find_priv_file!("admin_main.html")
      |> File.read!()
      |> String.replace("__ADMIN_TITLE__", Html.escape(panel.title))
      |> String.replace("__ADMIN_PREFIX__", Html.escape(panel.prefix))
      |> String.replace("__BASE_JSON__", JSON.encode!(panel.prefix))

    Response.html(html, 200)
  end

  defp dispatch_authorized(panel, req, "api/" <> action) do
    with nil <- require_admin_call(req) do
      handle_admin_api(panel, req, action)
    end
  end

  defp dispatch_authorized(_panel, _req, _), do: Response.json(%{"error" => "Not found"}, 404)

  defp handle_admin_api(panel, _req, "schema") do
    {groups, items} = discover(panel)
    perms_list = Permissions.discover_in_project(panel.project)
    roles = Permissions.list_roles()
    user_groups = Permissions.list_user_groups()

    Response.json(%{
      "title" => panel.title,
      "prefix" => panel.prefix,
      "user" => current_admin_user(),
      "hasStudio" => panel.has_studio,
      "groups" => groups,
      "items" => items,
      "counts" => %{"groups" => length(groups), "items" => length(items)},
      "rbacSummary" => %{
        "dbAvailable" => Db.has_connection?(),
        "permissions" => length(perms_list),
        "roles" => length(roles),
        "groups" => length(user_groups)
      }
    })
  end

  defp handle_admin_api(panel, req, "invoke") do
    if req.method != "POST" do
      Response.json(%{"error" => "Method not allowed"}, 405, %{"Allow" => "POST"})
    else
      body = Request.json(req) || %{}
      item_id = to_string(body["id"] || "")
      args = body["args"] || %{}
      {_groups, items} = discover(panel)

      case Enum.find(items, &(&1["id"] == item_id)) do
        nil ->
          Response.json(%{"error" => "Unknown admin action '#{item_id}'"}, 404)

        item ->
          if item["ability"] != nil and not Auth.can?(item["ability"]) and not admin_role?(current_admin_user()) do
            Response.json(%{"error" => "Forbidden: requires '#{item["ability"]}'"}, 403)
          else
            invoke_item(item, args, req)
          end
      end
    end
  end

  defp handle_admin_api(panel, _req, "rbac") do
    users =
      if Db.has_connection?() and Schema.has_table?(Auth.table_name()) do
        Db.table(Auth.table_name()) |> Query.limit(200) |> Query.get() |> Enum.map(&Auth.strip_password/1)
      else
        []
      end

    Response.json(%{
      "dbAvailable" => Db.has_connection?(),
      "permissions" => Permissions.discover_in_project(panel.project),
      "roles" => Permissions.list_roles(),
      "groups" => Permissions.list_user_groups(),
      "users" => users
    })
  end

  defp handle_admin_api(_panel, req, "rbac/permissions") do
    body = Request.json(req) || %{}

    case req.method do
      "POST" ->
        key = body["key"] || ""
        label = body["label"] || ""
        category = body["category"] || "General"
        description = body["description"] || ""

        id =
          Permissions.save_custom_permission(key,
            label: label,
            category: category,
            description: description
          )

        Response.json(%{
          "ok" => true,
          "id" => id,
          "permission" => %{"id" => id, "key" => key, "label" => label, "category" => category, "description" => description}
        })

      "DELETE" ->
        key = body["key"] || Map.get(req.query, "key", "")
        Permissions.delete_custom_permission(key)
        Response.json(%{"ok" => true})

      _ ->
        Response.json(%{"error" => "Method not allowed"}, 405)
    end
  end

  defp handle_admin_api(_panel, req, "rbac/roles") do
    body = Request.json(req) || %{}

    case req.method do
      "POST" ->
        perms = List.wrap(body["permissions"] || [])

        role =
          if body["id"] do
            Permissions.update_role(body["id"],
              name: body["name"],
              slug: body["slug"],
              description: body["description"] || "",
              permissions: perms
            )
          else
            Permissions.create_role(body["name"] || "Role",
              slug: body["slug"],
              description: body["description"] || "",
              permissions: perms
            )
          end

        Response.json(%{"ok" => true, "role" => role})

      "DELETE" ->
        id = body["id"] || Map.get(req.query, "id")
        Permissions.delete_role(id)
        Response.json(%{"ok" => true})

      _ ->
        Response.json(%{"error" => "Method not allowed"}, 405)
    end
  end

  defp handle_admin_api(_panel, req, "rbac/groups") do
    body = Request.json(req) || %{}

    case req.method do
      "POST" ->
        rids = List.wrap(body["roleIds"] || [])
        mids = List.wrap(body["memberIds"] || [])

        grp =
          if body["id"] do
            Permissions.update_user_group(body["id"],
              name: body["name"],
              slug: body["slug"],
              description: body["description"] || "",
              role_ids: rids,
              member_ids: mids
            )
          else
            Permissions.create_user_group(body["name"] || "Group",
              slug: body["slug"],
              description: body["description"] || "",
              role_ids: rids,
              member_ids: mids
            )
          end

        Response.json(%{"ok" => true, "group" => grp})

      "DELETE" ->
        id = body["id"] || Map.get(req.query, "id")
        Permissions.delete_user_group(id)
        Response.json(%{"ok" => true})

      _ ->
        Response.json(%{"error" => "Method not allowed"}, 405)
    end
  end

  defp handle_admin_api(_panel, req, "rbac/inspect") do
    uid = Map.get(req.query, "userId", "")
    check_key = Map.get(req.query, "check", "")
    info = Permissions.inspect_user(uid)

    out =
      if check_key != "" do
        Map.put(info, "checkResult", %{"key" => check_key, "allowed" => Permissions.allowed?(check_key, info["user"])})
      else
        info
      end

    Response.json(out)
  end

  defp handle_admin_api(_panel, _req, action) do
    Response.json(%{"error" => "Unknown Admin API route: #{action}"}, 404)
  end

  defp invoke_item(%{"id" => "registered:" <> raw_id}, args, req) do
    case Map.get(Admin.registered(), raw_id) do
      nil ->
        Response.json(%{"error" => "Registered admin handler not found"}, 404)

      entry ->
        try do
          res =
            case :erlang.fun_info(entry.handler, :arity) do
              {:arity, 0} -> entry.handler.()
              {:arity, 1} -> entry.handler.(args)
              {:arity, 2} -> entry.handler.(args, req)
            end

          case res do
            %Response{} = r -> r
            data -> Response.json(%{"ok" => true, "result" => data})
          end
        rescue
          e in ValidationError -> Response.json(%{"error" => e.message, "errors" => e.errors}, 422)
          e in RpcError -> Response.json(%{"error" => e.message, "data" => e.data}, e.status)
          e -> Response.json(%{"error" => Exception.message(e)}, 500)
        end
    end
  end

  defp invoke_item(%{"function" => fqn}, args, req) do
    case ServerRegistry.get(fqn) do
      nil ->
        Response.json(%{"error" => "Function '#{fqn}' not found"}, 404)

      entry ->
        try do
          bound = ServerRegistry.bind_arguments!(entry.params || [], args, fqn)

          res =
            Attributes.call_for_rpc(entry, bound, req, fn ->
              apply(entry.handler, bound)
            end)

          case res do
            %Response{} = r -> r
            data -> Response.json(%{"ok" => true, "result" => data})
          end
        rescue
          e in ValidationError -> Response.json(%{"error" => e.message, "errors" => e.errors}, 422)
          e in RpcError -> Response.json(%{"error" => e.message, "data" => e.data}, e.status)
          e -> Response.json(%{"error" => Exception.message(e)}, 500)
        end
    end
  end

  @doc "Auto-discovers endpoints, RPCs, admin-annotated functions, and `Lyn.Admin.register/3` handlers."
  def discover(%__MODULE__{} = panel) do
    rt = Project.route_table(panel.project)

    ep_items =
      rt.endpoints
      |> Enum.flat_map(fn ep ->
        fn_meta = ep.function
        adm = fn_meta.admin

        cond do
          is_map(adm) and Map.get(adm, :hidden) == true ->
            []

          is_map(adm) ->
            [build_discovered_item("endpoint:#{ep.method}:#{ep.path}", "endpoint", fn_meta, adm, ep.method, ep.path, "attribute")]

          panel.auto_discover and convention_admin?(fn_meta, ep.path) ->
            [build_discovered_item("endpoint:#{ep.method}:#{ep.path}", "endpoint", fn_meta, %{}, ep.method, ep.path, "convention")]

          panel.include_all ->
            [build_discovered_item("endpoint:#{ep.method}:#{ep.path}", "endpoint", fn_meta, %{}, ep.method, ep.path, "all")]

          true ->
            []
        end
      end)

    rpc_items =
      ServerRegistry.all()
      |> Enum.reject(&(&1.route != nil))
      |> Enum.flat_map(fn fn_meta ->
        adm = fn_meta.admin

        cond do
          is_map(adm) and Map.get(adm, :hidden) == true ->
            []

          is_map(adm) ->
            [build_discovered_item("admin_rpc:#{fn_meta.fqn}", "admin_rpc", fn_meta, adm, "POST", "/_lyn/rpc", "attribute")]

          panel.auto_discover and convention_admin?(fn_meta, nil) ->
            [build_discovered_item("rpc:#{fn_meta.fqn}", rpc_kind(fn_meta), fn_meta, %{}, "POST", "/_lyn/rpc", "convention")]

          panel.include_all ->
            [build_discovered_item("rpc:#{fn_meta.fqn}", rpc_kind(fn_meta), fn_meta, %{}, "POST", "/_lyn/rpc", "all")]

          true ->
            []
        end
      end)

    reg_items =
      Admin.registered()
      |> Map.values()
      |> Enum.reject(& &1.hidden)
      |> Enum.map(fn e ->
        auto_load = if is_nil(e.auto_load), do: Admin.default_auto_load(e.type), else: e.auto_load

        %{
          "id" => e.id,
          "kind" => "admin_rpc",
          "discovery" => "registered",
          "group" => e.group,
          "groupSlug" => slugify(e.group),
          "type" => e.type,
          "title" => e.title,
          "description" => e.description,
          "icon" => e.icon,
          "order" => e.order,
          "ability" => e.ability,
          "fields" => e.fields,
          "columns" => e.columns,
          "confirm" => e.confirm,
          "danger" => e.danger,
          "autoLoad" => auto_load,
          "submitLabel" => e.submit_label,
          "params" => e.params,
          "method" => "POST",
          "path" => "#{panel.prefix}/api/invoke"
        }
      end)

    items = (ep_items ++ rpc_items ++ reg_items) |> Enum.sort_by(&{&1["order"], &1["title"]})

    reg_groups = Admin.groups()

    groups =
      items
      |> Enum.group_by(& &1["group"])
      |> Enum.map(fn {gname, gitems} ->
        cfg = Map.get(reg_groups, gname, %{})

        %{
          "name" => gname,
          "slug" => slugify(gname),
          "icon" => Map.get(cfg, :icon, "") |> then(&if(&1 == "", do: infer_group_icon(gname), else: &1)),
          "order" => Map.get(cfg, :order, 100),
          "description" => Map.get(cfg, :description, ""),
          "count" => length(gitems)
        }
      end)
      |> Enum.sort_by(&{&1["order"], &1["name"]})

    {groups, items}
  end

  # A function no page calls isn't open to RPC: the console runs it itself, as it does what is marked @admin
  defp rpc_kind(fn_meta), do: if(ServerRegistry.callable?(fn_meta), do: "rpc", else: "admin_rpc")

  defp convention_admin?(fn_meta, path) do
    (is_binary(path) and (String.contains?(path, "/admin") or String.contains?(path, "/api/admin"))) or
      String.starts_with?(fn_meta.name, "admin_") or
      String.contains?(String.downcase(fn_meta.fqn), ".admin.") or
      (fn_meta.auth != nil and is_binary(fn_meta.auth.ability) and String.contains?(String.downcase(fn_meta.auth.ability), "admin"))
  end

  defp build_discovered_item(id, kind, fn_meta, adm, method, path, discovery) do
    group = Map.get(adm, :group) || infer_group_name(fn_meta, path)
    type = (Map.get(adm, :type) || infer_panel_type(fn_meta, method)) |> to_string()
    title = Map.get(adm, :title) || Lyn.Runtime.Helpers.humanize(String.replace_prefix(fn_meta.name, "admin_", ""))
    params = extract_params(fn_meta.params || [], Map.get(adm, :fields, []), path, method)
    has_req_input = Enum.any?(params, &(&1["required"] == true))
    auto_load = case Map.get(adm, :auto_load) do nil -> Admin.default_auto_load(type) and not has_req_input; v -> !!v end

    %{
      "id" => id,
      "kind" => kind,
      "discovery" => discovery,
      "function" => fn_meta.fqn,
      "method" => method,
      "path" => path,
      "file" => fn_meta.file,
      "line" => fn_meta.line,
      "group" => group,
      "groupSlug" => slugify(group),
      "type" => type,
      "title" => title,
      "description" => Map.get(adm, :description, ""),
      "icon" => Map.get(adm, :icon, ""),
      "order" => Map.get(adm, :order, 100),
      "ability" => Map.get(adm, :ability) || (fn_meta.auth && fn_meta.auth.ability),
      "columns" => Map.get(adm, :columns, []),
      "confirm" => Map.get(adm, :confirm),
      "danger" => !!Map.get(adm, :danger, String.contains?(fn_meta.name, ["delete", "purge", "reset", "drop"])),
      "autoLoad" => auto_load,
      "submitLabel" => Map.get(adm, :submit_label),
      "params" => params
    }
  end

  defp extract_params(params, field_overrides, path, method) do
    overrides =
      if is_map(field_overrides) do
        Map.new(field_overrides, fn {k, v} -> {to_string(k), v} end)
      else
        %{}
      end

    params
    |> Enum.reject(&(to_string(&1.type) in ["Request", "Lyn.Http.Request"]))
    |> Enum.map(fn p ->
      ov = Map.get(overrides, p.name, %{})
      is_file = to_string(p.type) in ["UploadedFile", "Lyn.Http.UploadedFile"]
      in_path = is_binary(path) and (String.contains?(path, "{#{p.name}}") or String.contains?(path, ":#{p.name}"))

      input =
        Map.get(ov, :type) || Map.get(ov, "type") ||
          cond do
            is_file -> "file"
            p.type in [:bool, :boolean] -> "checkbox"
            p.type in [:int, :integer, :float, :number] -> "number"
            p.type in [:list, :array, :map] -> "json"
            String.contains?(p.name, ["password", "secret", "token"]) -> "password"
            String.contains?(p.name, "email") -> "email"
            String.contains?(p.name, ["body", "content", "description", "sql", "csv", "json", "markdown"]) -> "textarea"
            true -> "text"
          end

      source =
        cond do
          in_path -> "path"
          is_file -> "file"
          method in ["POST", "PUT", "PATCH"] -> "body"
          method in ["GET", "DELETE"] -> "query"
          true -> "arg"
        end

      %{
        "name" => p.name,
        "label" => Map.get(ov, :label) || Map.get(ov, "label") || Lyn.Runtime.Helpers.humanize(p.name),
        "input" => to_string(input),
        "type" => to_string(p.type || "any"),
        "source" => source,
        "required" => Map.get(ov, :required, not p.optional),
        "default" => Map.get(ov, :default, p.default),
        "options" => Map.get(ov, :options) || Map.get(ov, "options"),
        "placeholder" => Map.get(ov, :placeholder) || Map.get(ov, "placeholder"),
        "help" => Map.get(ov, :help) || Map.get(ov, "help")
      }
    end)
  end

  defp infer_panel_type(fn_meta, method) do
    n = String.downcase(fn_meta.name)

    cond do
      String.contains?(n, "import") -> "import"
      String.contains?(n, ["kpi", "stat", "metric", "overview", "summary"]) -> "stats"
      String.contains?(n, ["chart", "breakdown", "distribution", "trend"]) -> "chart"
      String.contains?(n, ["log", "audit", "activity", "event"]) -> "log"
      String.contains?(n, ["list", "index", "users", "tasks", "items", "all_"]) -> "table"
      String.contains?(n, ["get_", "show_", "detail", "inspect"]) -> "detail"
      method in ["POST", "PUT", "PATCH"] and length(fn_meta.params || []) > 0 -> "form"
      true -> "action"
    end
  end

  defp infer_group_name(_fn_meta, path) when is_binary(path) do
    case Regex.run(~r/\/admin\/([A-Za-z0-9_-]+)/, path) do
      [_, seg] -> Lyn.Runtime.Helpers.humanize(seg)
      _ -> "General"
    end
  end

  defp infer_group_name(_, _), do: "General"

  defp infer_group_icon(name) do
    low = String.downcase(name)

    cond do
      String.contains?(low, ["dash", "over", "kpi"]) -> "dashboard"
      String.contains?(low, ["user", "team", "member", "staff"]) -> "users"
      String.contains?(low, ["task", "audit", "order", "sprint"]) -> "tasks"
      String.contains?(low, ["op", "maint", "sys", "set", "config"]) -> "settings"
      String.contains?(low, ["mail", "notif"]) -> "mail"
      String.contains?(low, ["db", "data"]) -> "database"
      true -> "folder"
    end
  end

  defp render_login(panel, req) do
    dev_picker =
      if panel.allow_loopback_dev and not Env.is_production?() and Studio.loopback_ip?(req.raw_peer) do
        admins = dev_admin_accounts()

        opts =
          if admins == [] do
            "<button type=\"button\" class=\"dev-btn\" data-dev-id=\"\">Sign in as Local Admin</button>"
          else
            Enum.map_join(admins, "", fn a ->
              "<button type=\"button\" class=\"dev-btn\" data-dev-id=\"#{Html.escape(a["id"])}\">#{Html.escape(a["name"] || a["email"])} (#{Html.escape(a["role"])})</button>"
            end)
          end

        "<div class=\"dev-box\"><div class=\"dev-title\">Localhost Quick Admin Sign-In (Dev Only)</div>#{opts}</div>"
      else
        ""
      end

    studio_link = if panel.has_studio, do: "<a href=\"/_lyn/studio\">Open Studio</a>", else: ""

    html =
      Studio.find_priv_file!("admin_login.html")
      |> File.read!()
      |> String.replace("__ADMIN_TITLE__", Html.escape(panel.title))
      |> String.replace("__ADMIN_PREFIX__", Html.escape(panel.prefix))
      |> String.replace("__BASE_JSON__", JSON.encode!(panel.prefix))
      |> String.replace("__DEV_PICKER__", dev_picker)
      |> String.replace("__STUDIO_LINK__", studio_link)

    Response.html(html, 200)
  end

  defp render_forbidden(panel, reason) do
    html =
      Studio.find_priv_file!("admin_forbidden.html")
      |> File.read!()
      |> String.replace("__ADMIN_TITLE__", Html.escape(panel.title))
      |> String.replace("__BASE_JSON__", JSON.encode!(panel.prefix))
      |> String.replace("__REASON__", Html.escape(reason))

    Response.html(html, 403)
  end

  defp require_admin_call(req) do
    sfs = String.downcase(Request.header(req, "sec-fetch-site", ""))
    origin = Request.header(req, "origin")
    host = Request.header(req, "host")

    cond do
      Request.header(req, @header) != "1" ->
        Response.json(%{"error" => "Missing X-Lyn-Admin header"}, 403)

      sfs != "" and not (sfs in ["same-origin", "none"]) ->
        Response.json(%{"error" => "Cross-site Admin API call blocked"}, 403)

      is_binary(origin) and origin != "" and String.downcase(origin) != "null" and not Request.same_origin?(origin, host) ->
        Response.json(%{"error" => "Cross-origin Admin API call blocked"}, 403)

      true ->
        nil
    end
  end

  defp host_error(%__MODULE__{} = panel, req) do
    host = Request.header(req, "host", "")
    env_hosts = (Env.raw(@hosts_env) || "") |> String.split(",", trim: true) |> Enum.map(&String.trim/1)
    allowed = (panel.allowed_hosts ++ env_hosts) |> Enum.map(&(Request.parse_host_port(&1, 80) |> elem(0) |> String.downcase()))
    unguarded_dev? = is_nil(panel.guard) and is_nil(panel.ability) and is_nil(panel.authenticate) and not has_env_credentials?()

    cond do
      host == "" ->
        nil

      allowed != [] ->
        {h, _} = Request.parse_host_port(host, 80)
        if String.downcase(h) in allowed, do: nil, else: "Host '#{h}' not allowed for Admin Console"

      unguarded_dev? ->
        {h, _} = Request.parse_host_port(host, 80)
        low = String.downcase(h)
        if low == "localhost" or String.ends_with?(low, ".localhost") or Request.valid_ip?(low), do: nil, else: "Host '#{h}' not allowed in unguarded dev mode"

      true ->
        nil
    end
  end

  defp with_security_headers(resp) do
    Response.with_headers(resp, %{
      "Cache-Control" => "no-store",
      "X-Content-Type-Options" => "nosniff",
      "X-Frame-Options" => "DENY",
      "Content-Security-Policy" => "frame-ancestors 'none'",
      "Cross-Origin-Resource-Policy" => "same-origin",
      "Referrer-Policy" => "no-referrer"
    })
  end

  defp slugify(s) do
    s |> to_string() |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "-") |> String.trim("-") |> case do "" -> "general"; v -> v end
  end
end
