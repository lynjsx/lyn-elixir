defmodule Lyn.Admin.AdminPanel do
  @moduledoc """
  The Admin Console at `/_lyn/admin`: a page for the people who run an app, made of its functions marked `@admin`, with
  Access Control for roles and permissions.

  The page is the same file in every Lyn port, and docs/studio-api.md of lyn-php says what it asks. In production there is
  no console without somebody who may come in: a guard, an ability, an authenticator, or `LYN_ADMIN_PASSWORD_HASH`.
  """

  alias Lyn.{Auth, Db, Permissions, Project, State}
  alias Lyn.Admin.{Access, AccessControl, Discovery, SignIn}
  alias Lyn.Dev.{ErrorPage, Gate, Mask, PortInfo, SharedPages, Studio}
  alias Lyn.Http.{Attributes, JsonBody, Request, Response, SafeJson}
  alias Lyn.Runtime.{Html, RpcError, ServerRegistry}
  alias Lyn.Service.Mesh
  alias Lyn.Validation.ValidationError

  @prefix "/_lyn/admin"
  @header "x-lyn-admin"

  @doc "The console's address, unless `prefix:` gives another."
  def prefix, do: @prefix

  defstruct project: nil,
            prefix: @prefix,
            title: "Lyn Admin",
            guard: nil,
            ability: nil,
            authenticate: nil,
            built_in_login: true,
            require_login: nil,
            allow_loopback_dev: false,
            development: false,
            auto_discover: true,
            include_all: false,
            allowed_hosts: [],
            has_studio: false,
            rpc_path: "/_lyn/rpc"

  @doc """
  Options: `guard:` (a function of the request), `ability:`, `authenticate:` (of an identity and a password, and the
  request), `title:`, `built_in_login: false`, `require_login:`, `auto_discover: false`, `include_all: true`,
  `allowed_hosts:` and `prefix:`. The rest is set by `Lyn.Http.App`.
  """
  def new(%Project{} = project, opts \\ []) do
    fields = Enum.reject(opts, fn {_, value} -> value == nil end)
    unknown = Keyword.keys(fields) -- (%__MODULE__{} |> Map.from_struct() |> Map.keys())
    if unknown != [], do: raise(ArgumentError, "The admin console has no option #{Enum.map_join(unknown, ", ", &inspect/1)}")

    for {name, arities} <- [guard: [1], authenticate: [2, 3]], fun = fields[name], not Enum.any?(arities, &is_function(fun, &1)) do
      raise ArgumentError, "#{name}: takes a function with #{Enum.join(arities, " or ")} argument(s)"
    end

    title = if project.name in [nil, ""], do: "Lyn Admin", else: "#{project.name} Admin"
    explicit? = Enum.any?([:guard, :ability, :authenticate], &(fields[&1] != nil)) or Access.env_credentials?()
    panel = struct!(__MODULE__, Keyword.merge([title: title, allow_loopback_dev: not explicit?], fields))

    %{
      panel
      | project: project,
        prefix: if(String.trim(panel.prefix, "/") == "", do: @prefix, else: "/" <> String.trim(panel.prefix, "/")),
        title: to_string(panel.title),
        ability: panel.ability && to_string(panel.ability)
    }
  end

  @doc "Whether a password for the console is in the environment."
  defdelegate has_env_credentials?, to: Access, as: :env_credentials?

  def handles?(%__MODULE__{prefix: prefix}, path) when is_binary(path), do: path == prefix or String.starts_with?(path, prefix <> "/")

  # --- Routes -----------------------------------------------------------------------------------------------------------

  def handle(%__MODULE__{} = panel, %Request{} = req) do
    panel |> route(req, String.replace_prefix(req.path, panel.prefix, "")) |> with_security_headers()
  end

  # (whether somebody must sign in is asked of the database too, so a call may fail before it is known who calls)
  defp route(panel, req, "/api/" <> _ = sub), do: answer(fn -> routed(panel, req, sub) end, req)
  defp route(panel, req, sub), do: routed(panel, req, sub)

  @unreachable "The database can't be reached, so Lyn can't check who may use this console. The server's terminal or log has the details."
  @unreadable "The database can't be reached, so roles and accounts can't be shown. The server's terminal or log has the details."

  # Whether the app has accounts decides whether the console asks for a sign-in. When its database can't say, nobody gets in
  defp routed(panel, req, sub) do
    api? = String.starts_with?(sub, "/api/")

    case known(fn -> admitted(panel, req, sub, api?) end) do
      {:ok, action} -> action.()
      {:unreachable, e} -> unreachable(e, req, if(api?, do: fn -> error(503, @unreachable) end, else: fn -> forbidden(panel, req, @unreachable) end))
    end
  end

  # (the console's own questions to the database only: what a panel does with one is the panel's)
  defp known(fun) do
    {:ok, fun.()}
  rescue
    e in [Db.Error, Auth.Store.Unreachable] -> {:unreachable, e}
  end

  defp unreachable(e, req, answer) do
    ServerRegistry.report(e, "#{req.method} #{req.path}: the console's accounts")
    answer.()
  end

  # What answers the request, once it is known who asks
  defp admitted(panel, req, sub, api?) do
    refusal = Access.refusal(panel, req)

    cond do
      refusal != nil ->
        {:refused, why} = refusal
        # (a quick sign-in whose cookie is used from elsewhere is over)
        SignIn.current(panel, req)
        fn -> error(403, why) end

      sub == "/login" ->
        fn -> if req.method in ["GET", "HEAD"], do: page(req, 200, fn -> login_page(panel, req) end), else: wrong_method("GET, HEAD") end

      sub in ["/api/login", "/api/logout", "/api/dev-login"] ->
        response = admin_call(req, fn -> if req.method == "POST", do: sign_in(sub, panel, req), else: wrong_method("POST") end)
        fn -> response end

      true ->
        access = Access.check(panel, req)
        fn -> enter(access, panel, req, sub, api?) end
    end
  end

  defp enter(access, panel, req, sub, api?) do
    case access do
      {:ok, access} ->
        if access.user, do: Auth.act_as(access.user)

        cond do
          sub in ["", "/"] -> if req.method in ["GET", "HEAD"], do: page(req, 200, fn -> SharedPages.page("admin.html", values(panel)) end), else: wrong_method("GET, HEAD")
          api? -> admin_call(req, fn -> api(panel, req, String.replace_prefix(sub, "/api/", ""), access) end)
          true -> Response.text("Not Found", 404)
        end

      :need_login ->
        cond do
          api? or Request.expects_json?(req) -> error(401, "Unauthenticated")
          panel.built_in_login -> page(req, 200, fn -> login_page(panel, req) end)
          true -> Response.redirect(Auth.login_redirect(), external: true)
        end

      {:forbidden, reason} ->
        if api?, do: error(403, "Forbidden"), else: forbidden(panel, req, reason)
    end
  end

  defp forbidden(panel, req, reason), do: page(req, 403, fn -> SharedPages.page("admin-forbidden.html", Map.put(values(panel), "__REASON__", Html.escape(reason))) end)

  defp page(%Request{method: "HEAD"}, status, _render), do: Response.html("", status)
  defp page(_req, status, render), do: Response.html(render.(), status)

  defp values(panel) do
    %{"__BASE_JSON__" => SharedPages.script_json(panel.prefix), "__ADMIN_TITLE__" => Html.escape(panel.title), "__ADMIN_PREFIX__" => Html.escape(panel.prefix)}
  end

  defp login_page(panel, req) do
    # (the page itself needs no accounts: signing in says that they can't be read)
    {accounts, at_localhost?} =
      case known(fn -> {SignIn.quick_accounts(panel, req), Access.quick_at_localhost?(panel, req)} end) do
        {:ok, found} -> found
        {:unreachable, _} -> {[], false}
      end

    accounts = for account <- accounts, do: account |> SignIn.shown() |> Map.update!("id", &to_string/1)
    login = %{"studioUrl" => studio_url(panel), "devAccounts" => accounts}
    login = if at_localhost?, do: Map.put(login, "openAtLocalhost", true), else: login
    SharedPages.page("admin-login.html", Map.put(values(panel), "__LOGIN_JSON__", SharedPages.script_json(login)))
  end

  defp studio_url(panel), do: if(panel.has_studio, do: Studio.prefix())

  defp sign_in("/api/login", panel, req), do: panel |> SignIn.login(req) |> signed_in()
  defp sign_in("/api/dev-login", panel, req), do: panel |> SignIn.quick(req) |> signed_in()

  defp sign_in("/api/logout", _panel, _req) do
    SignIn.logout()
    reply(%{"ok" => true})
  end

  defp signed_in({:ok, user}), do: reply(%{"ok" => true, "user" => user})
  defp signed_in({:error, status, message}), do: error(status, message)
  defp signed_in({:error, 429, message, seconds}), do: error(429, message, %{"Retry-After" => Integer.to_string(seconds)})

  # A call from the console's own page: another site's page can't send the header, and the browser says who does
  defp admin_call(req, action) do
    cond do
      Request.header(req, @header) != "1" -> error(403, "Missing X-Lyn-Admin header")
      not Gate.from_own_page?(req) -> error(403, "Cross-site requests to Lyn Admin are not allowed")
      Gate.other_origin?(req) -> error(403, "Cross-origin requests to Lyn Admin are not allowed")
      true -> action.()
    end
  end

  defp answer(action, req) do
    action.()
  rescue
    e in JsonBody.Error ->
      error(e.status, e.message)

    e in RpcError ->
      error(e.status, e.message)

    e ->
      ServerRegistry.report(e, "#{req.method} #{req.path}")
      error(500, ErrorPage.told(e, req, "Internal Server Error"))
  end

  defp reply(data, status \\ 200, headers \\ %{}), do: Response.make(SafeJson.encode(data), "application/json; charset=utf-8", status, headers)
  defp error(status, message, headers \\ %{}), do: reply(%{"ok" => false, "error" => Mask.message(message)}, status, headers)
  defp wrong_method(allowed), do: error(405, "Method Not Allowed", %{"Allow" => allowed})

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

  # --- The API ----------------------------------------------------------------------------------------------------------

  defp api(panel, req, "rbac" <> rest = action, access) when rest == "" or binary_part(rest, 0, 1) == "/" do
    if Access.may_use_rbac?(access) do
      case known(fn -> AccessControl.call(action, req, access, panel.project) end) do
        {:ok, {:ok, data}} -> reply(Map.put(data, "ok", true))
        {:ok, {:error, status, message}} -> error(status, message)
        {:ok, {:method, allowed}} -> wrong_method(allowed)
        # (what is refused while saving, such as a full disk, is the developer's to see)
        {:unreachable, e} -> if req.method == "GET", do: unreachable(e, req, fn -> error(503, @unreadable) end), else: raise(e)
      end
    else
      error(403, "Access Control is for administrators and accounts with the '#{Access.rbac_ability()}' permission.")
    end
  end

  defp api(panel, %Request{method: "GET"}, "schema", access), do: reply(schema(panel, access))
  defp api(_panel, %Request{method: "GET"}, "docs", _access), do: reply(Map.put(PortInfo.admin_docs(), "ok", true))
  defp api(_panel, _req, action, _access) when action in ["schema", "docs"], do: wrong_method("GET")
  defp api(panel, %Request{method: "POST"} = req, "invoke", access), do: invoke(panel, req, access)
  defp api(_panel, _req, "invoke", _access), do: wrong_method("POST")
  defp api(_panel, _req, _action, _access), do: error(404, "Unknown admin API endpoint")

  defp schema(panel, access) do
    if panel.development, do: Project.refresh(panel.project)
    # Who is limited to an ability doesn't see what they can't use. On the developer's own machine everything shows.
    show = if panel.ability != nil or panel.guard != nil, do: &Access.may_use?(&1["ability"], access), else: fn _ -> true end
    {groups, items, _} = Discovery.find(panel.project, auto_discover: panel.auto_discover, include_all: panel.include_all, show: show)
    kinds = Enum.frequencies_by(items, & &1["kind"])

    %{
      "ok" => true,
      "title" => panel.title,
      "prefix" => panel.prefix,
      "rpcPath" => panel.rpc_path,
      "studioUrl" => studio_url(panel),
      "mode" => if(Access.explicit?(panel), do: "guarded", else: "dev-loopback"),
      "loggedIn" => access.user != nil,
      "loginAvailable" => known(fn -> Access.backend(panel) != nil end) == {:ok, true},
      "user" => SignIn.shown(access.user),
      "framework" => PortInfo.framework(panel.project),
      "features" => PortInfo.admin_features(),
      "text" => PortInfo.admin_text(),
      "rbacSummary" => rbac_summary(panel),
      "counts" => %{
        "total" => length(items),
        "groups" => length(groups),
        "endpoints" => kinds["endpoint"] || 0,
        "rpcs" => kinds["rpc"] || 0,
        "adminRpcs" => kinds["admin_rpc"] || 0,
        "byType" => Enum.frequencies_by(items, & &1["type"])
      },
      "groups" => groups,
      "items" => items
    }
  end

  # (the console is there while the database can't be read: Access Control says why)
  defp rbac_summary(panel) do
    %{
      "permissions" => length(Permissions.discover_in_project(panel.project)),
      "roles" => length(Permissions.list_roles()),
      "groups" => length(Permissions.list_user_groups())
    }
  rescue
    _ -> %{"permissions" => 0, "roles" => 0, "groups" => 0}
  end

  # --- Running a panel --------------------------------------------------------------------------------------------------

  defp invoke(panel, req, access) do
    body = JsonBody.of(req)
    id = body |> JsonBody.text("id") |> String.trim()
    args = Map.get(body.fields, "args") || %{}
    {_groups, items, handlers} = if id == "", do: {[], [], %{}}, else: Discovery.find(panel.project, auto_discover: panel.auto_discover, include_all: panel.include_all)
    item = Enum.find(items, &(&1["id"] == id))

    cond do
      id == "" -> error(400, "Specify an admin item id")
      not is_map(args) -> error(422, "\"args\" must be an object with the names of the arguments")
      item == nil -> error(404, "Unknown admin action '#{String.slice(id, 0, 200)}'")
      not Access.may_use?(item["ability"], access) -> error(403, "Forbidden")
      item["hasUpload"] and item["kind"] == "endpoint" -> error(400, "A file is sent to the endpoint itself: #{item["method"]} #{item["path"]}, as multipart/form-data")
      true -> run(item, handlers[id], args, req)
    end
  end

  defp run(item, handler, args, req) do
    State.pput(:lyn_admin_granted, true)
    from = System.monotonic_time(:microsecond)
    {status, answer} = Attributes.with_request(req, fn -> outcome(item, handler, args, req) end)
    answer = if is_binary(answer["error"]), do: Map.update!(answer, "error", &Mask.message/1), else: answer
    answer = Map.merge(answer, %{"ok" => status < 400, "status" => status, "durationMs" => Float.round((System.monotonic_time(:microsecond) - from) / 1000, 2)})
    reply(answer, if(status >= 400, do: status, else: 200))
  end

  defp outcome(item, handler, args, req) do
    case result(item, handler, args, req) do
      %Response{} = response -> {response.status, response_body(response)}
      {:lyn_failed, status, message, data} -> {status, failure(message, data)}
      result -> {200, %{"result" => result}}
    end
  rescue
    e in ValidationError ->
      {422, %{"error" => e.message, "errors" => e.errors}}

    e in RpcError ->
      {e.status, failure(e.message, e.data)}

    e ->
      case ServerRegistry.map_exception(e) do
        %RpcError{} = mapped ->
          {mapped.status, failure(mapped.message, mapped.data)}

        _ ->
          ServerRegistry.report(e, "Admin #{item["fn"]}")
          {500, %{"error" => ErrorPage.told(e, req, "Internal Server Error")}}
      end
  end

  defp response_body(response) do
    body = IO.iodata_to_binary(response.body || "")
    result = case JSON.decode(body) do {:ok, data} -> data; _ -> body end
    if response.status >= 400, do: %{"error" => error_text(result, response.status), "result" => result}, else: %{"result" => result}
  end

  defp error_text(%{"error" => message}, _status) when is_binary(message), do: message
  defp error_text(_, status), do: "The function answered with #{status}"

  defp failure(message, nil), do: %{"error" => message}
  defp failure(message, data), do: %{"error" => message, "data" => data}

  defp result(_item, {:registered, handler}, args, req) do
    cond do
      is_function(handler, 0) -> handler.()
      is_function(handler, 1) -> handler.(args)
      true -> handler.(args, req)
    end
  end

  defp result(item, {:function, meta}, args, req) do
    # A function of a service that runs elsewhere is called there, with the console's word that it may
    service = Map.get(meta, :service)

    cond do
      item["kind"] != "endpoint" and not ServerRegistry.guard_allows?(meta.fqn, args) ->
        {:lyn_failed, 403, "Forbidden", nil}

      is_binary(service) and service != "" and Mesh.should_forward?(service) ->
        case Mesh.forward_rpc(service, meta.fqn, args, req, console: true) do
          {:ok, result} -> result
          {:error, status, message, data} -> {:lyn_failed, status, message, data}
        end

      true ->
        requests = for param <- meta.params || [], Discovery.request?(param), into: %{}, do: {to_string(param.name), req}
        bound = ServerRegistry.bind_arguments!(meta.params || [], Map.merge(args, requests), meta.fqn)
        Attributes.call_for_rpc(meta, bound, req, fn -> apply(meta.handler, bound) end)
    end
  end

  # --- Functions marked @admin, wherever they are called ---------------------------------------------------------------

  @doc """
  Whether a function is for the console only: marked `@admin`, with neither `@auth` nor an enforced `@permission` of its
  own. `@admin hidden: true` says that a function isn't part of the console, and `@admin public: true` that everyone
  may call it, although it is.
  """
  def admin_only?(meta) do
    admin = Map.get(meta, :admin)

    is_map(admin) and admin[:hidden] != true and admin[:public] != true and is_nil(Map.get(meta, :auth)) and
      not Enum.any?(Map.get(meta, :permissions, []), &Map.get(&1, :enforce, true))
  end

  @doc """
  Checks a call to `meta` that came in over RPC or at an address of its own. A function for the console only needs what
  opening the console needs; anybody else is refused. A call from the console's page acts as who is signed in there.
  """
  def check_call(meta, %Request{} = req) do
    panel = State.pget(:lyn_admin_panel)
    guarded? = Map.get(meta, :auth) != nil or Map.get(meta, :permissions, []) != []

    cond do
      State.pget(:lyn_admin_granted, false) ->
        :ok

      admin_only?(meta) ->
        if is_nil(panel), do: {:forbidden, "Forbidden: only for the admin console"}, else: check_admin_only(panel, meta, req)

      guarded? and panel != nil and (Request.header(req, @header) != nil or in_console?(meta)) ->
        with false <- refused_call?(panel, req), {:ok, %{user: %{} = user}} <- Access.check(panel, req), do: Auth.act_as(user)
        :ok

      true ->
        :ok
    end
  end

  defp check_admin_only(panel, meta, req) do
    # RPC calls have shown that they don't come from another site; for an address, that has to be seen
    rpc? = Request.header(req, ServerRegistry.header()) == "1"

    if (rpc? and Access.refusal(panel, req) != nil) or (not rpc? and refused_call?(panel, req)) do
      {:forbidden, "Forbidden: only for the admin console"}
    else
      case Access.check(panel, req) do
        {:ok, access} -> if Access.may_use?(meta.admin[:ability], access), do: :ok, else: {:forbidden, "Forbidden"}
        :need_login -> {:unauthenticated, "#{panel.prefix}/login"}
        {:forbidden, _reason} -> {:forbidden, "Forbidden: only for the admin console"}
      end
    end
  end

  defp in_console?(meta), do: match?(%{} = admin when not is_map_key(admin, :hidden) or admin.hidden != true, Map.get(meta, :admin))

  defp refused_call?(panel, req), do: Access.refusal(panel, req) != nil or not from_console?(panel, req)

  # The console's page sends its header to its own API. An endpoint it asks at the endpoint's address, as any script of the
  # site would. Without a sign-in (in development) nothing but what the browser says keeps another site's page out
  defp from_console?(panel, req) do
    case Request.header(req, @header) do
      nil -> Gate.script_of_own_page?(req) and (not Access.open?(panel) or Request.header(req, "sec-fetch-site") != nil or req.method not in ["GET", "HEAD"])
      header -> header == "1" and Gate.from_own_page?(req) and not Gate.other_origin?(req)
    end
  end
end
