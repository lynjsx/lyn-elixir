defmodule Lyn.Admin.Access do
  @moduledoc """
  Who gets into the Admin Console. In this order: a `guard`, an `ability`, a sign-in (an authenticator, a password in the
  environment, or an administrator of the users table), and with none of them, in development, the developer's own
  computer.
  """

  alias Lyn.{Auth, Db, Permissions}
  alias Lyn.Admin.{AdminPanel, SignIn}
  alias Lyn.Config.Env
  alias Lyn.Db.Schema
  alias Lyn.Dev.Gate
  alias Lyn.Http.{LocalVisitor, Request}
  alias Lyn.Runtime.ServerRegistry

  @hosts_env "LYN_ADMIN_HOSTS"
  @roles ~w(admin super superadmin super_admin owner)
  @rbac "admin.rbac"

  @doc "What `role` in the users table says of an administrator."
  def roles, do: @roles

  @doc "The permission that lets somebody who isn't an administrator into Access Control."
  def rbac_ability, do: @rbac

  @doc """
  Whether nobody may be answered at all, before it matters who is signed in: `{:refused, why}` or nil. Another site's page
  can reach this machine under a name of its own (DNS rebinding), also when a password is configured; and a console that
  nothing protects answers this machine only.
  """
  def refusal(%AdminPanel{} = panel, %Request{} = req) do
    local? = open?(panel) or (not own_rule?(panel) and (not env_credentials?() or development?(panel)))
    allowed = Gate.allowed_names(panel.allowed_hosts, @hosts_env)
    host = if local? or allowed != [], do: Gate.refused_host(req, allowed, numbers: local?)

    cond do
      host != nil ->
        {:refused, "Lyn Admin does not answer to Host '#{host}'. Add #{@hosts_env}=#{host} to .env, or pass allowed_hosts to Lyn.Http.App.admin/2."}

      open?(panel) and not LocalVisitor.local?(req.raw_peer, req.headers) ->
        {:refused,
         "Lyn Admin is restricted to localhost in dev mode unless an ability, authenticator, or guard is configured" <> LocalVisitor.reason(req.headers)}

      true ->
        nil
    end
  end

  @doc """
  Whether the request may use the console, once `refusal/2` has nothing against it: `{:ok, %{user: user, full: full}}`,
  `:need_login` or `{:forbidden, reason}`. `full` is an administrator of the whole console.
  """
  def check(%AdminPanel{} = panel, %Request{} = req) do
    cond do
      Env.is_production?() and not explicit?(panel) ->
        {:forbidden, "In production, the console needs a guard, an ability, an authenticator or LYN_ADMIN_PASSWORD_HASH."}

      is_function(panel.guard, 1) ->
        if panel.guard.(req) === true, do: {:ok, let_in(panel, req)}, else: {:forbidden, "Your request was rejected by the configured admin guard."}

      # (require_login: false, on the developer's computer: nobody is asked for)
      panel.require_login == false and open?(panel) ->
        {:ok, %{let_in(panel, req) | full: true}}

      true ->
        signed_in(panel, SignIn.current(panel, req))
    end
  end

  # Whom the guard let in. It decides alone, so the console is there too while sessions or accounts can't be read. Then nobody
  # knows whether it is an administrator, or what else they may do: they get what asks for no ability
  defp let_in(panel, req) do
    session = SignIn.current(panel, req)
    user = (session && session.user) || Auth.user()
    %{user: user, full: user == nil or administrator?(user)}
  rescue
    e in [Db.Error, Auth.Store.Unreachable] ->
      ServerRegistry.report(e, "The admin console: who is signed in")
      %{user: nil, full: false}
  end

  defp signed_in(panel, session) do
    cond do
      panel.ability != nil ->
        user = (session && session.user) || Auth.user()

        cond do
          is_nil(user) -> :need_login
          session != nil and session.trusted -> {:ok, %{user: user, full: true}}
          Auth.user_can?(user, panel.ability) -> {:ok, %{user: user, full: administrator?(user)}}
          true -> {:forbidden, "Signed-in account lacks the required '#{panel.ability}' permission."}
        end

      login_required?(panel) ->
        cond do
          is_nil(session) -> :need_login
          session.trusted -> {:ok, %{user: session.user, full: true}}
          # Without a role, `authenticate` vouches for whom it lets in
          panel.authenticate != nil -> {:ok, %{user: session.user, full: role(session.user) == "" or administrator?(session.user)}}
          true -> {:ok, %{user: session.user, full: true}}
        end

      open?(panel) ->
        {:ok, %{user: Auth.user(), full: true}}

      # (a password or authenticator that nobody is asked for protects nothing)
      panel.require_login == false and explicit?(panel) ->
        {:forbidden, "In production, require_login: false needs a guard or an ability: otherwise everyone could come in."}

      true ->
        {:forbidden, "The console needs a guard, an ability, an authenticator or LYN_ADMIN_PASSWORD_HASH."}
    end
  end

  @doc "Whether the app says who may come in, with code or a password."
  def explicit?(%AdminPanel{} = panel), do: own_rule?(panel) or env_credentials?()

  defp own_rule?(panel), do: panel.guard != nil or panel.ability != nil or panel.authenticate != nil

  @doc """
  A console in development that only the developer's computer protects: nothing says who may come in, or
  `require_login: false` says that nobody signs in.
  """
  def open?(%AdminPanel{} = panel), do: not Env.is_production?() and (unruled?(panel) or (panel.require_login == false and not own_guard?(panel)))

  defp unruled?(panel), do: panel.allow_loopback_dev and not explicit?(panel)
  defp own_guard?(panel), do: panel.guard != nil or panel.ability != nil

  @doc "Whether the app is being developed here: with hot reloading, or without anything that says who may come in."
  def development?(%AdminPanel{} = panel), do: not Env.is_production?() and (panel.allow_loopback_dev or panel.development)

  @doc "Whether LYN_ADMIN_PASSWORD_HASH or LYN_ADMIN_PASSWORD is set."
  def env_credentials?, do: env("LYN_ADMIN_PASSWORD_HASH") != nil or env("LYN_ADMIN_PASSWORD") != nil

  @doc "A variable from .env or the environment; nil when it is empty."
  def env(name) do
    Enum.find_value([Env.raw(name), System.get_env(name)], fn value ->
      if is_binary(value) and String.trim(value) != "", do: String.trim(value)
    end)
  end

  @doc "What a sign-in is checked against: `:authenticate`, `:env`, `:users` or nil."
  def backend(%AdminPanel{} = panel) do
    cond do
      panel.authenticate != nil -> :authenticate
      env_credentials?() -> :env
      users_table?() -> :users
      true -> nil
    end
  end

  defp login_required?(%AdminPanel{require_login: flag}) when is_boolean(flag), do: flag
  defp login_required?(panel), do: backend(panel) != nil

  def users_table?, do: Db.has_connection?() and Schema.has_table?(Auth.table_name())

  @doc "Whether accounts of the users table sign in here, and only administrators may: nothing else says who."
  def needs_administrator?(%AdminPanel{} = panel), do: not explicit?(panel) and users_table?()

  @doc """
  The sign-in without a password, for the developer: in development, with nothing that says who may come in, from this
  computer, and at an address that is this computer's. (A name in LYN_ADMIN_HOSTS isn't enough: it may be a tunnel's.)
  """
  def quick_sign_in?(%AdminPanel{} = panel, %Request{} = req), do: developer?(panel, req) and this_computer?(req)

  @doc "A developer for whom the quick sign-in would work at localhost, but not at the name in the address."
  def quick_at_localhost?(%AdminPanel{} = panel, %Request{} = req), do: developer?(panel, req) and not this_computer?(req) and users_table?()

  defp developer?(panel, req), do: not Env.is_production?() and unruled?(panel) and LocalVisitor.local?(req.raw_peer, req.headers)

  defp this_computer?(req) do
    host = Request.header(req, "host", "")
    String.trim(host, " ") |> String.trim("\t") == "" or LocalVisitor.local_host?(host)
  end

  @doc "An administrator by the role of the account, or by the ability or permission `admin` or `*`."
  def administrator?(user), do: admin_role?(user) or (is_map(user) and (Auth.user_can?(user, "admin") or Auth.user_can?(user, "*")))

  def admin_role?(user), do: is_map(user) and role(user) in @roles

  defp role(user) do
    case Map.get(user, "role") do
      role when is_binary(role) or is_atom(role) -> role |> to_string() |> String.trim() |> String.downcase()
      _ -> ""
    end
  end

  @doc """
  Whether a panel's or a function's own ability lets this visitor use it. It decides for an administrator too; a login
  that isn't an account (a password in the environment) has no abilities to ask for.
  """
  def may_use?(nil, _access), do: true
  def may_use?("", _access), do: true
  def may_use?(_ability, %{user: nil, full: full}), do: full
  def may_use?(ability, %{user: user}), do: Auth.user_can?(user, ability) or (is_nil(user[Auth.id_column()]) and admin_role?(user))

  @doc "Entering the console isn't enough to change who may do what, or a support account could give itself everything."
  def may_use_rbac?(%{full: full, user: user}), do: full or (user != nil and Auth.user_can?(user, @rbac))

  @doc "The first of `permissions` that this visitor can't give or take, because they don't have it themselves. Or nil."
  def not_held(%{full: true}, _permissions), do: nil

  def not_held(%{user: user}, permissions) do
    held = Permissions.effective_permissions(user)
    Enum.find(permissions, fn permission -> not Enum.any?(held, &Permissions.matches?(&1, permission)) end)
  end
end
