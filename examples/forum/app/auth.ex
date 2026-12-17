defmodule Forum.App.Auth do
  @moduledoc """
  Session-backed authentication, viewer summary, rate-limited sign-in, sign-up, and demo sign-in.
  """

  alias Lyn.{Auth, Page, State}
  alias Lyn.Auth.Session
  alias Lyn.Http.Request
  alias Lyn.Runtime.RpcError
  alias Forum.App.{Format, Seed, Users}

  @login_max_failures 5
  @login_lockout_seconds 60

  def current_user do
    case Auth.user() do
      %{} = u -> u
      _ -> nil
    end
  end

  def require_user do
    current_user() || raise RpcError.new("Sign in to do that.", 401)
  end

  def page_user do
    case current_user() do
      %{} = u ->
        u

      _ ->
        next = Page.path() || "/"
        Page.redirect("/login?next=" <> URI.encode_www_form(next))
    end
  end

  def viewer_key do
    case current_user() do
      %{"id" => id} ->
        "u:#{id}"

      _ ->
        raw =
          case State.pget(:lyn_req_current) do
            %Request{} = req ->
              "#{req.ip}|#{Request.header(req, "user-agent", "")}"

            _ ->
              sid = Session.id() || ""
              "#{sid}|"
          end

        "a:" <> (:crypto.hash(:sha256, raw) |> Base.encode16(case: :lower) |> binary_part(0, 20))
    end
  end

  def viewer_summary do
    case current_user() do
      nil ->
        nil

      u ->
        %{
          "id" => Format.to_int(u["id"]),
          "username" => to_string(u["username"]),
          "name" => to_string(u["display_name"]),
          "hue" => Format.to_int(u["hue"]),
          "role" => to_string(u["role"]),
          "trust" => Format.to_int(u["trust_level"]),
          "reputation" => Format.to_int(u["reputation"]),
          "suspended" => Users.suspended?(u)
        }
    end
  end

  def safe_next(next) do
    next = to_string(next || "/")

    if String.starts_with?(next, "/") and
         not String.starts_with?(next, "//") and
         not String.starts_with?(next, "/login") and
         not String.starts_with?(next, "/signup") do
      next
    else
      "/"
    end
  end

  def sign_in(login, password, next \\ "/") do
    fails = Format.to_int(Session.get("login_fails", 0))
    since = Format.to_int(Session.get("login_first_fail", 0))
    now = System.system_time(:second)

    if fails >= @login_max_failures and now - since < @login_lockout_seconds do
      wait = @login_lockout_seconds - (now - since)
      raise RpcError.new("Too many attempts. Wait #{wait} seconds and try again.", 429)
    end

    case Users.verify_login(login, password) do
      nil ->
        expired = now - since >= @login_lockout_seconds
        Session.put("login_fails", if(expired, do: 1, else: fails + 1))
        Session.put("login_first_fail", if(expired, do: now, else: since))
        raise RpcError.new("That username or password is not right.", 401)

      u ->
        uid = Format.to_int(u["id"])
        Session.regenerate()
        Session.forget("login_fails")
        Session.forget("login_first_fail")
        Session.put("uid", uid)
        Session.put("_lyn_auth_id", uid)
        Auth.clear_cache()
        safe_next(next)
    end
  end

  def sign_up(username, display_name, email, password) do
    if current_user() != nil do
      "/"
    else
      id = Users.create_user(username, display_name, email, password)
      Session.regenerate()
      Session.put("uid", id)
      Session.put("_lyn_auth_id", id)
      Auth.clear_cache()
      "/?welcome=1"
    end
  end

  def sign_out do
    Session.invalidate()
    Auth.clear_cache()
    "/"
  end

  def demo_sign_in(username, next \\ "/") do
    if username not in ["ada", "mira", "tomas", "sam", "felix"] do
      raise RpcError.new("Not a demo account.", 403)
    end

    sign_in(username, Seed.demo_password(), next)
  end
end
