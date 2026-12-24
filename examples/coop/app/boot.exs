alias Lyn.{Auth, Db}
alias Lyn.Db.Migrator

root = Path.expand("..", __DIR__)

coop_data_dir =
  case System.get_env("COOP_DATA_DIR") do
    d when is_binary(d) and d != "" -> String.trim_trailing(d, "/")
    _ -> Path.join(root, "database")
  end

File.mkdir_p!(coop_data_dir)

if not Db.has_connection?() do
  Db.connect("sqlite:" <> Path.join(coop_data_dir, "coop.sqlite"), wal: true)
  Migrator.new(Path.join(root, "database/migrations")) |> Migrator.migrate()
end

Auth.configure(
  table: "members",
  id_column: "id",
  password_column: "passwordHash",
  login_redirect: "/login",
  current_user_resolver: fn ->
    if Code.ensure_loaded?(Coop.Ui.Actions.Auth) do
      Coop.Ui.Actions.Auth.current_member()
    else
      nil
    end
  end,
  impersonatable_accounts: fn limit ->
    if Code.ensure_loaded?(Coop.Ui.Data.Store) and Code.ensure_loaded?(Coop.Ui.Actions.Auth) do
      Coop.Ui.Data.Store.list_sanitized_members()
      |> Enum.take(limit)
      |> Enum.map(fn m -> Map.put(m, "role", Coop.Ui.Actions.Auth.role_label(m)) end)
    else
      []
    end
  end
)
