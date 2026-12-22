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
    Localhost Quick Admin Sign-In (in development, at this computer, while nothing else says who gets in).
  - Auto-discovery of `@admin` endpoints/RPCs, convention `/admin`/`admin_*` routes, and `Lyn.Admin.register/3`.
  - All 9 typed renderers + CSV Import/Export + Tab Docs + 9-guide Documentation dock +
    Full Granular RBAC Console (`#rbac/roles`, `#rbac/groups`, `#rbac/permissions`, `#rbac/inspect`).
  """

  alias Lyn.{Admin, Auth, Db, Permissions, Project, State}
  alias Lyn.Auth.{RateLimiter, Session}
  alias Lyn.Config.Env
  alias Lyn.Db.{Query, Schema}
  alias Lyn.Dev.Studio
  alias Lyn.Http.{Attributes, LocalVisitor, Request, Response}
  alias Lyn.Runtime.{Html, RpcError, ServerRegistry}
  alias Lyn.Validation.ValidationError

  @prefix "/_lyn/admin"
  @header "x-lyn-admin"
  @hosts_env "LYN_ADMIN_HOSTS"
  @session_key "_lyn_admin_auth"
  @rbac_ability "admin.rbac"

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
            has_studio: false,
            development: false,
            rpc_path: "/_lyn/rpc"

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
      has_studio: !!Keyword.get(opts, :has_studio, false),
      rpc_path: Keyword.get(opts, :rpc_path, "/_lyn/rpc")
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
            {:ok, access} ->
              if access.user, do: Auth.act_as(access.user)
              dispatch_authorized(panel, req, sub, access)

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

  # Who is let in. Being signed in to the app is not enough: without an `ability` only a login made here counts, and
  # with one the ability decides. Returns {:ok, access}, :need_login or {:forbidden, reason}.
  defp authorize_admin(%__MODULE__{} = panel, req) do
    session = admin_session(panel, req)

    cond do
      is_function(panel.guard, 1) ->
        if panel.guard.(req) === true,
          do: {:ok, %{user: (session && session.user) || Auth.user(), full: true}},
          else: {:forbidden, "Access denied by admin guard"}

      ungated?(panel) and Env.is_production?() ->
        {:forbidden, "Admin Console is fail-closed in production without configured authentication"}

      open?(panel) and not LocalVisitor.local?(req.raw_peer, req.headers) ->
        {:forbidden, "Unguarded Admin Console is restricted to loopback in development" <> LocalVisitor.reason(req.headers)}

      panel.ability != nil ->
        user = (session && session.user) || Auth.user()

        cond do
          is_nil(user) -> :need_login
          session != nil and session.trusted -> {:ok, %{user: user, full: true}}
          Auth.user_can?(user, panel.ability) -> {:ok, %{user: user, full: console_admin?(user)}}
          true -> {:forbidden, "Missing required admin ability '#{panel.ability}'"}
        end

      should_require_login?(panel) ->
        cond do
          is_nil(session) -> :need_login
          session.trusted -> {:ok, %{user: session.user, full: true}}
          # Without a role, `authenticate` vouches for whom it lets in
          panel.authenticate != nil -> {:ok, %{user: session.user, full: role_of(session.user) == "" or console_admin?(session.user)}}
          console_admin?(session.user) -> {:ok, %{user: session.user, full: true}}
          true -> {:forbidden, "This account is not an administrator"}
        end

      true ->
        {:ok, %{user: Auth.user(), full: true}}
    end
  end

  defp ungated?(%__MODULE__{} = panel) do
    is_nil(panel.guard) and is_nil(panel.ability) and is_nil(panel.authenticate) and not has_env_credentials?()
  end

  # In development, a console that nothing protects but being at this computer
  defp open?(%__MODULE__{} = panel) do
    not Env.is_production?() and (ungated?(panel) or (is_nil(panel.guard) and is_nil(panel.ability) and not should_require_login?(panel)))
  end

  defp should_require_login?(%__MODULE__{require_login: flag}) when is_boolean(flag), do: flag

  defp should_require_login?(%__MODULE__{} = panel) do
    panel.authenticate != nil or has_env_credentials?() or users_table?()
  end

  defp users_table?, do: Db.has_connection?() and Schema.has_table?(Auth.table_name())

  @doc """
  Whether a function is for the console only: marked `@admin`, with neither `@auth` nor an enforced `@permission` of its
  own. `@admin hidden: true` says that a function isn't part of the console, and `@admin public: true` that everyone
  may call it, although it is.
  """
  def admin_only?(meta) do
    adm = Map.get(meta, :admin)

    is_map(adm) and Map.get(adm, :hidden) != true and Map.get(adm, :public) != true and is_nil(Map.get(meta, :auth)) and
      not Enum.any?(Map.get(meta, :permissions, []), &Map.get(&1, :enforce, true))
  end

  @doc """
  Checks a call to `meta` that came in over RPC or at an address of its own. A function for the console only needs what
  opening the console needs; anybody else is refused. A call from the console's page acts as who is signed in there.
  """
  def check_call(meta, %Request{} = req) do
    panel = State.pget(:lyn_admin_panel)
    from_console? = Request.header(req, @header) != nil

    cond do
      State.pget(:lyn_admin_granted, false) ->
        :ok

      admin_only?(meta) ->
        if is_nil(panel), do: {:forbidden, "Forbidden: only for the admin console"}, else: check_admin_only(panel, meta, req)

      from_console? and is_map(Map.get(meta, :auth) || List.first(Map.get(meta, :permissions, []))) and panel != nil ->
        with nil <- host_error(panel, req),
             nil <- require_admin_call(req),
             {:ok, %{user: %{} = user}} <- authorize_admin(panel, req) do
          Auth.act_as(user)
        end

        :ok

      true ->
        :ok
    end
  end

  defp check_admin_only(panel, meta, req) do
    # RPC calls have shown that they don't come from another site; an address needs the console's header for that
    refused = host_error(panel, req) || (Request.header(req, ServerRegistry.header()) != "1" && require_admin_call(req))

    if refused do
      {:forbidden, "Forbidden: only for the admin console"}
    else
      case authorize_admin(panel, req) do
        {:ok, access} ->
          if ability_holds?(Map.get(meta.admin, :ability), access), do: :ok, else: {:forbidden, "Forbidden"}

        :need_login ->
          {:unauthenticated, "#{panel.prefix}/login"}

        {:forbidden, _reason} ->
          {:forbidden, "Forbidden: only for the admin console"}
      end
    end
  end

  # An item's own ability decides, also for an administrator. A login that isn't an account has no abilities to ask for.
  defp ability_holds?(nil, _access), do: true
  defp ability_holds?(ability, %{user: nil, full: full}) when is_binary(ability), do: full

  defp ability_holds?(ability, %{user: user}) do
    Auth.user_can?(user, ability) or (is_nil(Map.get(user, Auth.id_column())) and admin_role?(user))
  end

  # The account signed in here, as it is now: a role or a password changed since counts at once
  defp admin_session(panel, req) do
    case Session.get(@session_key) do
      # Made without a password: only for who could make it now. Lyn up to 0.4.0 made "dev" ones, also for visitors of a
      # tunnel, and none of those counts
      %{"user" => user, "source" => %{"kind" => kind} = source} when kind in ["quick", "dev"] ->
        found = if dev_login?(panel, req), do: recheck(user, source)
        if is_nil(found), do: end_quick_session(source)
        found

      %{"user" => user, "source" => source} ->
        recheck(user, source)

      _ ->
        nil
    end
  end

  # It signed in to the app as well, which ends with it
  defp end_quick_session(source) do
    Session.forget(@session_key)
    if source["id"] != nil and to_string(Auth.id()) == to_string(source["id"]), do: Auth.logout()
  end

  defp recheck(user, %{"kind" => "env", "mark" => mark}) do
    if has_env_credentials?() and mark == env_mark(), do: %{user: user, trusted: true}
  end

  defp recheck(user, %{"kind" => "authenticate"} = source), do: %{user: user, trusted: source["trusted"] === true}

  defp recheck(user, %{"kind" => "quick"} = source) do
    cond do
      is_nil(source["id"]) -> %{user: user, trusted: true}
      row = account_row(source["id"]) -> %{user: Auth.strip_password(row), trusted: true}
      true -> nil
    end
  end

  defp recheck(_user, %{"kind" => "db", "id" => id, "mark" => mark}) do
    row = account_row(id)
    if row != nil and password_mark(row) == mark, do: %{user: Auth.strip_password(row), trusted: false}
  end

  defp recheck(_user, _source), do: nil

  defp account_row(id) do
    if users_table?(), do: Db.table(Auth.table_name()) |> Query.find(id, Auth.id_column())
  end

  defp password_mark(row), do: digest(to_string(Map.get(row, Auth.password_column())))
  defp env_mark, do: digest("#{env_identity()}|#{Env.raw("LYN_ADMIN_PASSWORD_HASH")}|#{Env.raw("LYN_ADMIN_PASSWORD")}")
  defp digest(text), do: :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)
  defp env_identity, do: String.downcase(Env.raw("LYN_ADMIN_EMAIL") || Env.raw("LYN_ADMIN_USER") || "admin")

  defp role_of(user), do: user |> Map.get("role") |> to_string() |> String.trim() |> String.downcase()

  defp admin_role?(user), do: is_map(user) and role_of(user) in ~w(admin super superadmin super_admin owner)

  # Entering the console isn't enough to change who may do what, or a support account could give itself everything
  defp rbac_error("rbac" <> _, %{full: full, user: user}) do
    unless full or (user != nil and Auth.user_can?(user, @rbac_ability)) do
      Response.json(%{"error" => "Access Control needs an administrator, or the '#{@rbac_ability}' permission"}, 403)
    end
  end

  defp rbac_error(_action, _access), do: nil

  # Who manages roles without being an administrator gives, takes and edits only permissions they hold themselves
  defp not_held(%{full: true}, _keys), do: nil

  defp not_held(%{user: user}, keys) do
    case Enum.find(keys, &(not Permissions.allowed?(&1, user))) do
      nil -> nil
      key -> Response.json(%{"error" => "You don't hold the '#{key}' permission yourself"}, 403)
    end
  end

  defp role_keys(nil), do: []
  defp role_keys(id), do: (Permissions.get_role(id) || %{})["permissions"] || []

  defp group_keys(nil), do: []
  defp group_keys(id), do: (Permissions.get_user_group(id) || %{})["effectivePermissions"] || []

  # An administrator of the whole console
  defp console_admin?(user), do: admin_role?(user) or Auth.user_can?(user, "admin") or Auth.user_can?(user, "*")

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
            {:ok, user, source} -> finish_login(panel, req, user, source)
            :error -> Response.json(%{"error" => "Invalid credentials"}, 401)
          end
      end
    else
      %Response{} = resp -> resp
    end
  end

  defp finish_login(panel, req, user, source) do
    clean = Auth.strip_password(user)
    trusted? = source["kind"] == "env" or source["trusted"] === true

    refused =
      cond do
        trusted? -> nil
        panel.ability != nil -> if Auth.user_can?(clean, panel.ability), do: nil, else: "Account lacks required admin ability"
        source["kind"] == "db" and not console_admin?(clean) -> "This account is not an administrator"
        true -> nil
      end

    if refused do
      Auth.logout()
      Response.json(%{"error" => refused}, 403)
    else
      RateLimiter.clear("lyn_admin_login:#{req.ip}")
      start_session(clean, source)
      Response.json(%{"ok" => true, "user" => clean})
    end
  end

  defp start_session(user, source) do
    Session.regenerate()
    Session.put(@session_key, %{"user" => user, "source" => source})
  end

  # Answers {:ok, user, source}: source says what the login rests on, to check it again at every request
  defp verify_credentials(%__MODULE__{authenticate: cb}, identity, password, req) when is_function(cb) do
    res =
      case :erlang.fun_info(cb, :arity) do
        {:arity, 3} -> cb.(identity, password, req)
        {:arity, 2} -> cb.(identity, password)
        _ -> false
      end

    case res do
      true ->
        {:ok, %{"email" => identity, "name" => identity, "role" => "admin"}, %{"kind" => "authenticate", "trusted" => true}}

      %{} = user ->
        user = Auth.strip_password(user)
        if Map.has_key?(user, Auth.id_column()), do: Auth.login(user)
        {:ok, user, %{"kind" => "authenticate"}}

      _ ->
        :error
    end
  end

  defp verify_credentials(_panel, identity, password, _req) do
    cond do
      has_env_credentials?() ->
        expected_id = env_identity()
        id_ok? = byte_size(String.downcase(identity)) == byte_size(expected_id) and :crypto.hash_equals(String.downcase(identity), expected_id)
        pw_hash = Env.raw("LYN_ADMIN_PASSWORD_HASH") || ""
        pw_plain = Env.raw("LYN_ADMIN_PASSWORD") || ""

        pw_ok? =
          cond do
            pw_hash != "" -> Auth.verify(password, pw_hash)
            pw_plain != "" -> byte_size(password) == byte_size(pw_plain) and :crypto.hash_equals(password, pw_plain)
            true -> false
          end

        if id_ok? and pw_ok?,
          do: {:ok, %{"email" => expected_id, "name" => "Admin", "role" => "admin"}, %{"kind" => "env", "mark" => env_mark()}},
          else: :error

      users_table?() ->
        if Auth.attempt(%{"email" => String.downcase(identity), Auth.password_column() => password}) or
             Auth.attempt(%{"email" => identity, Auth.password_column() => password}) do
          row = account_row(Auth.id())
          {:ok, row, %{"kind" => "db", "id" => Auth.id(), "mark" => password_mark(row)}}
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

  defp handle_dev_login(%__MODULE__{} = panel, req) do
    with nil <- require_admin_call(req) do
      cond do
        not dev_login?(panel, req) ->
          Response.json(%{"error" => "Dev quick sign-in is only available on localhost in development"}, 403)

        req.method != "POST" ->
          Response.json(%{"error" => "Method not allowed"}, 405, %{"Allow" => "POST"})

        true ->
          body = Request.json(req) || %{}
          admins = dev_admin_accounts()
          wanted = body["id"]

          account =
            if wanted in [nil, ""], do: List.first(admins), else: Enum.find(admins, &(to_string(&1["id"]) == to_string(wanted)))

          cond do
            account != nil ->
              user = Auth.strip_password(account)
              Auth.login(user)
              start_session(user, %{"kind" => "quick", "id" => Map.get(user, Auth.id_column())})
              Response.json(%{"ok" => true, "user" => user})

            wanted in [nil, ""] ->
              # No administrator to pick: a login to the console, and to nobody's account in the app
              user = %{"name" => "Local Admin", "email" => "admin@localhost", "role" => "admin"}
              start_session(user, %{"kind" => "quick"})
              Response.json(%{"ok" => true, "user" => user})

            true ->
              Response.json(%{"error" => "No such administrator"}, 404)
          end
      end
    end
  end

  # Without a password, so only for the developer: in development, while nothing else says who gets in, at this computer,
  # and at a name of this computer. An allowed host name isn't enough: it may be a tunnel's
  defp dev_login?(%__MODULE__{} = panel, req), do: developer?(panel, req) and this_computer?(req)

  defp developer?(panel, req) do
    panel.allow_loopback_dev and ungated?(panel) and not Env.is_production?() and LocalVisitor.local?(req.raw_peer, req.headers)
  end

  # (every browser and tunnel sends Host)
  defp this_computer?(req) do
    host = Request.header(req, "host", "")
    host == "" or LocalVisitor.local_host?(host)
  end

  defp dev_admin_accounts do
    Auth.impersonatable_accounts(50)
    |> Enum.filter(&admin_role?/1)
  end

  defp dispatch_authorized(panel, _req, "", _access) do
    html =
      Studio.find_priv_file!("admin_main.html")
      |> File.read!()
      |> String.replace("__ADMIN_TITLE__", Html.escape(panel.title))
      |> String.replace("__ADMIN_PREFIX__", Html.escape(panel.prefix))
      |> String.replace("__BASE_JSON__", JSON.encode!(panel.prefix))

    Response.html(html, 200)
  end

  defp dispatch_authorized(panel, req, "api/" <> action, access) do
    with nil <- require_admin_call(req),
         nil <- rbac_error(action, access) do
      handle_admin_api(panel, req, action, access)
    end
  end

  defp dispatch_authorized(_panel, _req, _, _access), do: Response.json(%{"error" => "Not found"}, 404)

  defp handle_admin_api(panel, _req, "schema", access) do
    {groups, items} = discover(panel, access)
    perms_list = Permissions.discover_in_project(panel.project)
    roles = Permissions.list_roles()
    user_groups = Permissions.list_user_groups()

    Response.json(%{
      "title" => panel.title,
      "prefix" => panel.prefix,
      "user" => access.user,
      "framework" => "lyn-elixir",
      # The name is the shared page's; the version of the language is meant
      "phpVersion" => System.version(),
      "rpcPath" => panel.rpc_path,
      "studioUrl" => if(panel.has_studio, do: Studio.prefix()),
      "mode" => if(ungated?(panel), do: "dev-loopback", else: "guarded"),
      "loggedIn" => access.user != nil,
      "loginAvailable" => panel.authenticate != nil or has_env_credentials?() or users_table?(),
      "hasStudio" => panel.has_studio,
      "groups" => groups,
      "items" => items,
      "counts" => %{
        "items" => length(items),
        "total" => length(items),
        "groups" => length(groups),
        "endpoints" => Enum.count(items, &(&1["kind"] == "endpoint")),
        "rpcs" => Enum.count(items, &(&1["kind"] == "rpc")),
        "adminRpcs" => Enum.count(items, &(&1["kind"] == "admin_rpc")),
        "byType" => Enum.frequencies_by(items, & &1["type"])
      },
      "rbacSummary" => %{
        "dbAvailable" => Db.has_connection?(),
        "permissions" => length(perms_list),
        "roles" => length(roles),
        "groups" => length(user_groups)
      }
    })
  end

  defp handle_admin_api(panel, req, "invoke", access) do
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
          if ability_holds?(item["ability"], access) do
            State.pput(:lyn_admin_granted, true)
            invoke_item(item, args, req)
          else
            Response.json(%{"error" => "Forbidden: requires '#{item["ability"]}'"}, 403)
          end
      end
    end
  end

  defp handle_admin_api(panel, _req, "rbac", _access) do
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

  defp handle_admin_api(_panel, req, "rbac/permissions", access) do
    body = Request.json(req) || %{}

    case req.method do
      "POST" ->
        with nil <- not_held(access, [to_string(body["key"])]) do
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
        end

      "DELETE" ->
        with nil <- not_held(access, [to_string(body["key"] || Map.get(req.query, "key", ""))]) do
          key = body["key"] || Map.get(req.query, "key", "")
          Permissions.delete_custom_permission(key)
          Response.json(%{"ok" => true})
        end

      _ ->
        Response.json(%{"error" => "Method not allowed"}, 405)
    end
  end

  defp handle_admin_api(_panel, req, "rbac/roles", access) do
    body = Request.json(req) || %{}

    case req.method do
      "POST" ->
        with nil <- not_held(access, List.wrap(body["permissions"] || []) ++ role_keys(body["id"])) do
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
        end

      "DELETE" ->
        with nil <- not_held(access, role_keys(body["id"] || Map.get(req.query, "id"))) do
          id = body["id"] || Map.get(req.query, "id")
          Permissions.delete_role(id)
          Response.json(%{"ok" => true})
        end

      _ ->
        Response.json(%{"error" => "Method not allowed"}, 405)
    end
  end

  defp handle_admin_api(_panel, req, "rbac/groups", access) do
    body = Request.json(req) || %{}

    case req.method do
      "POST" ->
        with nil <- not_held(access, Enum.flat_map(List.wrap(body["roleIds"] || []), &role_keys/1) ++ group_keys(body["id"])) do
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
        end

      "DELETE" ->
        with nil <- not_held(access, group_keys(body["id"] || Map.get(req.query, "id"))) do
          id = body["id"] || Map.get(req.query, "id")
          Permissions.delete_user_group(id)
          Response.json(%{"ok" => true})
        end

      _ ->
        Response.json(%{"error" => "Method not allowed"}, 405)
    end
  end

  defp handle_admin_api(_panel, req, "rbac/inspect", _access) do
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

  defp handle_admin_api(_panel, _req, action, _access) do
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
  def discover(%__MODULE__{} = panel, access \\ nil) do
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
            [build_discovered_item(panel.project.root, "endpoint:#{ep.method}:#{ep.path}", "endpoint", fn_meta, adm, ep.method, ep.path, "attribute")]

          panel.auto_discover and convention_admin?(fn_meta, ep.path) ->
            [build_discovered_item(panel.project.root, "endpoint:#{ep.method}:#{ep.path}", "endpoint", fn_meta, %{}, ep.method, ep.path, "convention")]

          panel.include_all ->
            [build_discovered_item(panel.project.root, "endpoint:#{ep.method}:#{ep.path}", "endpoint", fn_meta, %{}, ep.method, ep.path, "all")]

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
            [build_discovered_item(panel.project.root, "admin_rpc:#{fn_meta.fqn}", "admin_rpc", fn_meta, adm, "POST", "/_lyn/rpc", "attribute")]

          panel.auto_discover and convention_admin?(fn_meta, nil) ->
            [build_discovered_item(panel.project.root, "rpc:#{fn_meta.fqn}", rpc_kind(fn_meta), fn_meta, %{}, "POST", "/_lyn/rpc", "convention")]

          panel.include_all ->
            [build_discovered_item(panel.project.root, "rpc:#{fn_meta.fqn}", rpc_kind(fn_meta), fn_meta, %{}, "POST", "/_lyn/rpc", "all")]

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
          "fn" => e.raw_id,
          "source" => "bootstrap",
          "placeholders" => [],
          "hasUpload" => false,
          "columns" => e.columns,
          "confirm" => e.confirm,
          "danger" => e.danger,
          "autoLoad" => auto_load,
          "submitLabel" => submit_label(e.submit_label, e.type),
          "params" => registered_params(e),
          "method" => "POST",
          "path" => "#{panel.prefix}/api/invoke"
        }
      end)

    items =
      (ep_items ++ rpc_items ++ reg_items)
      |> Enum.filter(&(is_nil(access) or ability_holds?(&1["ability"], access)))
      |> Enum.sort_by(&{&1["order"], &1["title"]})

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

  defp build_discovered_item(root, id, kind, fn_meta, adm, method, path, discovery) do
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
      "submitLabel" => submit_label(Map.get(adm, :submit_label), type),
      "fn" => fn_meta.fqn,
      "source" => "#{Path.relative_to(to_string(fn_meta.file), root)}:#{fn_meta.line}",
      "placeholders" => placeholders(path),
      "hasUpload" => Enum.any?(params, &(&1["source"] == "file")),
      "params" => params
    }
  end

  defp submit_label(text, _type) when is_binary(text) and text != "", do: text
  defp submit_label(_, type) when type in ["table", "log"], do: "Load"
  defp submit_label(_, type) when type in ["stats", "chart", "detail"], do: "Fetch"
  defp submit_label(_, "form"), do: "Submit"
  defp submit_label(_, "action"), do: "Run Action"
  defp submit_label(_, "import"), do: "Import CSV"
  defp submit_label(_, _), do: "Execute"

  defp placeholders(nil), do: []
  defp placeholders(path), do: Regex.scan(~r/\{([A-Za-z_][A-Za-z0-9_]*)\}/, path, capture: :all_but_first) |> List.flatten()

  # The fields of a function: from its arguments, each with what `fields:` says about it
  defp extract_params(params, field_overrides, path, method) do
    overrides = field_overrides |> named_fields() |> Map.new()
    in_path = placeholders(path)

    params
    |> Enum.reject(&(to_string(&1.type) in ["Request", "Lyn.Http.Request"]))
    |> Enum.map(fn p ->
      file? = to_string(p.type) in ["UploadedFile", "Lyn.Http.UploadedFile"]

      source =
        cond do
          p.name in in_path -> "path"
          file? -> "file"
          method in ["POST", "PUT", "PATCH"] -> "body"
          method in ["GET", "DELETE"] -> "query"
          true -> "arg"
        end

      # Without a type anything goes, also nothing; for the form it is a field like any other
      nullable? = p.nullable and p.type != nil

      describe_param(p.name, Map.get(overrides, p.name, %{}), %{
        type: p.type,
        input: if(file?, do: "file", else: infer_input(p.name, p.type)),
        source: source,
        nullable: nullable?,
        required: not p.optional and not nullable?,
        default: p.default
      })
    end)
  end

  # A registered function doesn't say what it takes: `params:` does, or `fields:` with the names
  defp registered_params(entry) do
    described = if entry.params != [], do: Enum.map(entry.params, &{to_string(field(&1, :name)), &1}), else: named_fields(entry.fields)

    for {name, options} <- described do
      type = field(options, :type)
      # In `params:` the control is `input`; in `fields:`, as in @admin, it is `type`
      input = field(options, :input) || if(entry.params == [], do: type)
      type = if input == "number" and type in [nil, "number"], do: :float, else: type

      describe_param(name, Map.put(Map.new(options, fn {k, v} -> {to_string(k), v} end), "type", input), %{
        type: type,
        input: infer_input(name, type),
        source: "arg",
        nullable: false,
        required: false,
        default: nil
      })
    end
  end

  defp describe_param(name, override, base) do
    options = choices(field(override, :options))
    kind = page_type(base.type)

    %{
      "name" => name,
      "label" => field(override, :label) || Lyn.Runtime.Helpers.humanize(name),
      "input" => to_string(field(override, :type) || if(options != [], do: "select", else: base.input)),
      "type" => to_string(base.type || "any"),
      "phpType" => kind,
      "source" => base.source,
      "required" => fetch_field(override, :required, base.required),
      "nullable" => base.nullable,
      "default" => fetch_field(override, :default, base.default),
      "options" => options,
      "placeholder" => field(override, :placeholder) || "",
      "help" => field(override, :help) || "",
      "min" => field(override, :min),
      "max" => field(override, :max),
      "step" => field(override, :step) || Map.get(%{"int" => "1", "float" => "any"}, kind),
      "rows" => field(override, :rows) || 3
    }
  end

  # The names that the console's page, which all of Lyn's languages share, has for types
  defp page_type(type) do
    case to_string(type) do
      t when t in ["int", "integer"] -> "int"
      t when t in ["float", "number"] -> "float"
      t when t in ["bool", "boolean"] -> "bool"
      t when t in ["list", "array", "map", "object"] -> "array"
      "" -> "mixed"
      t -> t
    end
  end

  defp infer_input(name, type) do
    case page_type(type) do
      "bool" -> "checkbox"
      t when t in ["int", "float"] -> "number"
      "array" -> "json"
      _ ->
        cond do
          String.contains?(name, ["password", "secret", "token"]) -> "password"
          String.contains?(name, "email") -> "email"
          String.contains?(name, ["body", "content", "description", "sql", "csv", "json", "markdown"]) -> "textarea"
          true -> "text"
        end
    end
  end

  # ["open", "paid"], %{"open" => "Open"}, or maps with a value and a label
  defp choices(options) when is_list(options) or is_map(options) do
    Enum.map(options, fn
      {value, label} -> %{"value" => to_string(value), "label" => to_string(label)}
      %{} = o -> %{"value" => to_string(field(o, :value)), "label" => to_string(field(o, :label) || field(o, :value))}
      value -> %{"value" => to_string(value), "label" => to_string(value)}
    end)
  end

  defp choices(_), do: []

  defp named_fields(fields) when is_map(fields) or is_list(fields), do: for({name, options} <- fields, do: {to_string(name), options})
  defp named_fields(_), do: []

  defp field(options, key), do: fetch_field(options, key, nil)

  defp fetch_field(options, key, default) do
    options = Map.new(options)
    Map.get(options, key, Map.get(options, to_string(key), default))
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
      if dev_login?(panel, req) do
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
        # The developer at another name of this computer, such as myapp.test
        if developer?(panel, req) and users_table?(),
          do: "<div class=\"dev-box\"><div class=\"dev-title\">Open this page at localhost to sign in without a password</div></div>",
          else: ""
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
    allowed = allowed_hosts(panel)
    {name, _} = Request.parse_host_port(host, 80)

    cond do
      host == "" -> nil
      String.downcase(name) in allowed -> nil
      local_names?(panel) -> if local_host?(req), do: nil, else: refused_host(name)
      allowed != [] -> refused_host(name)
      true -> nil
    end
  end

  # Whether the console answers at names of this computer only, and at the allowed ones: when nothing protects it, and in
  # development also with a password from the environment. (An app with a rule of its own is asked at any name.)
  defp local_names?(panel) do
    ungated?(panel) or open?(panel) or
      (is_nil(panel.guard) and is_nil(panel.ability) and is_nil(panel.authenticate) and not Env.is_production?() and
         (panel.allow_loopback_dev or panel.development))
  end

  defp refused_host(name), do: "Host '#{String.replace_invalid(name)}' not allowed for Admin Console. Add it to #{@hosts_env} if it is yours"

  defp allowed_hosts(panel) do
    env_hosts = (Env.raw(@hosts_env) || "") |> String.split(",", trim: true) |> Enum.map(&String.trim/1)
    Enum.map(panel.allowed_hosts ++ env_hosts, &(Request.parse_host_port(&1, 80) |> elem(0) |> String.downcase()))
  end

  # localhost or an address in numbers: names that a website can't point at this machine
  defp local_host?(req) do
    {name, _} = Request.parse_host_port(Request.header(req, "host", ""), 80)
    low = String.downcase(name)
    low == "" or low == "localhost" or String.ends_with?(low, ".localhost") or Request.valid_ip?(low)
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
