alias Lyn.{Auth, Context}
alias Lyn.Auth.Session

Code.compiler_options(ignore_module_conflict: true)

root = Path.expand("..", __DIR__)

app_files =
  [
    "app/format.ex",
    "app/markdown.ex",
    "app/db.ex",
    "app/users.ex",
    "app/notify.ex",
    "app/search.ex",
    "app/messages.ex",
    "app/moderation.ex",
    "app/forum.ex",
    "app/seed.ex",
    "app/auth.ex"
  ]
  |> Enum.map(&Path.join(root, &1))

{:ok, _mods, _diagnostics} = Kernel.ParallelCompiler.compile(app_files, return_diagnostics: true)

Forum.App.Db.ensure_ready(root)

Auth.configure(
  table: "users",
  id_column: "id",
  password_column: "password_hash",
  login_redirect: "/login",
  current_user_resolver: fn ->
    uid = Session.get("uid") || Session.get("_lyn_auth_id")

    case uid do
      id when is_integer(id) and id > 0 ->
        case Forum.App.Users.user_by_id(id) do
          nil ->
            nil

          u ->
            Forum.App.Users.touch_user(u)
            u
        end

      _ ->
        nil
    end
  end,
  impersonatable_accounts: fn limit ->
    Forum.App.Db.rows("SELECT * FROM users ORDER BY id ASC LIMIT ?", [limit])
    |> Enum.map(&Map.delete(&1, "password_hash"))
  end
)

Context.define("viewer", fn -> Forum.App.Auth.viewer_summary() end)

Context.define("unread", fn ->
  case Forum.App.Auth.current_user() do
    %{"id" => uid} -> Forum.App.Notify.unread_counts(uid)
    _ -> %{"notifications" => 0, "messages" => 0}
  end
end)
