defmodule Lyn.PermissionsTest do
  @moduledoc "Roles, groups and permission objects as code and the console change them: what is refused, and that it changes nothing."
  use ExUnit.Case, async: false

  alias Lyn.{Auth, Db, Permissions, Project}
  alias Lyn.Db.Query
  alias Lyn.Test.{DevApp, FullApp}

  setup do
    DevApp.reset()
    Db.connect("sqlite::memory:")
    on_exit(&DevApp.reset/0)
  end

  defp why(fun), do: assert_raise(ArgumentError, fun).message
  defp rows(table), do: Db.table(table) |> Query.get() |> length()

  test "a role or group that doesn't exist isn't given to anybody" do
    role = Permissions.create_role("Writers", permissions: ["notes.write"])
    group = Permissions.create_user_group("Desk", role_ids: [role["id"], "#{role["id"]}"], member_ids: [1, "1", " ", "x"])
    assert %{"roleIds" => [id], "memberIds" => ["1", "x"]} = group
    assert id == role["id"]

    for {what, fun} <- [
          {"Role #99", fn -> Permissions.create_user_group("Other", role_ids: [role["id"], 99]) end},
          {"Role #99", fn -> Permissions.update_user_group(group["id"], name: "Changed", role_ids: [99]) end},
          {"Role #99", fn -> Permissions.set_group_roles(group["id"], [99]) end},
          {"Role #99", fn -> Permissions.assign_role_to_group(group["id"], 99) end},
          {"Role #99", fn -> Permissions.assign_role_to_user(1, 99) end},
          {"Role #99", fn -> Permissions.set_role_permissions(99, ["a"]) end},
          {"Role #99", fn -> Permissions.update_role(99, name: "x") end},
          {"User group #77", fn -> Permissions.set_group_roles(77, [role["id"]]) end},
          {"User group #77", fn -> Permissions.assign_role_to_group(77, role["id"]) end},
          {"User group #77", fn -> Permissions.add_user_to_group(77, 1) end},
          {"User group #77", fn -> Permissions.set_group_members(77, [1]) end},
          {"User group #77", fn -> Permissions.update_user_group(77, name: "x") end}
        ],
        do: assert(why(fun) == what <> " not found.")

    assert Permissions.list_user_groups() == [group]
    assert {rows("lyn_group_roles"), rows("lyn_user_group_members"), rows("lyn_user_roles"), rows("lyn_role_permissions")} == {1, 2, 0, 1}
  end

  test "what is left of a role or a group that is gone gives nobody anything" do
    role = Permissions.create_role("Writers", permissions: ["notes.write"])
    group = Permissions.create_user_group("Desk", role_ids: [role["id"]], member_ids: [1])
    Permissions.assign_role_to_user(2, role["id"])

    may = fn id ->
      Permissions.clear_cache()
      "notes.write" in Permissions.effective_permissions(%{"id" => id})
    end

    assert may.(1) and may.(2)
    # (deleted with SQL, or by an older version)
    Db.statement("DELETE FROM lyn_user_groups WHERE id = ?", [group["id"]])
    assert not may.(1) and may.(2)
    Db.statement("DELETE FROM lyn_roles WHERE id = ?", [role["id"]])
    refute may.(2)
  end

  test "a list that can't be read is an error, not an empty one; and nobody is let in meanwhile" do
    path = Path.join(System.tmp_dir!(), "lyn_no_database_#{System.unique_integer([:positive])}.sqlite")
    File.write!(path, String.duplicate("not a database ", 300))
    on_exit(fn -> File.rm(path) end)
    Db.register("sqlite:" <> path)
    for list <- [&Permissions.list_roles/0, &Permissions.list_user_groups/0], do: assert_raise(Db.Error, "file is not a database", list)
    refute Permissions.has_tables?()
    assert Permissions.effective_permissions(%{"id" => 1, "role" => "writers"}) == []
  end

  test "through the console it is a refusal with that reason, for groups made and changed" do
    {_dir, _app, client} = FullApp.make()
    FullApp.studio(client, "migrations/run", %{})
    FullApp.fill()
    ada = Db.select_one("SELECT id FROM users WHERE name = 'Ada'")["id"]
    FullApp.admin(client, "dev-login", %{"id" => ada})
    save = fn body -> FullApp.refused(client, :admin, "rbac/groups", body) end
    assert save.(%{"name" => "Desk", "roleIds" => [987_654]}) == {422, "Role #987654 not found."}
    assert Permissions.list_user_groups() == []
    assert save.(%{"name" => "Desk", "roleIds" => []}) == {200, nil}
    assert [%{"id" => id}] = Permissions.list_user_groups()
    assert save.(%{"id" => id, "name" => "Desk 2", "roleIds" => [987_654]}) == {422, "Role #987654 not found."}
    assert [%{"name" => "Desk", "roleIds" => []}] = Permissions.list_user_groups()
  end

  test "given twice is given once, by hand or as a list, and what was given is what counts" do
    reads = Permissions.create_role("Readers", permissions: ["notes.read", "NOTES.READ ", ""])
    writes = Permissions.create_role("Writers", slug: "Writers!", permissions: ["notes:*"], description: "é 🍵 </script>", is_system: true)
    assert %{"slug" => "writers", "isSystem" => true, "permissions" => ["notes:*"], "description" => "é 🍵 </script>"} = writes
    desk = Permissions.create_user_group("Desk")
    for _ <- 1..2, do: assert(:ok == Permissions.assign_role_to_group(desk["id"], reads["id"]))
    for _ <- 1..2, do: assert(:ok == Permissions.add_user_to_group(desk["id"], 7))
    for _ <- 1..2, do: assert(:ok == Permissions.assign_role_to_user(7, writes["id"]))
    assert {rows("lyn_group_roles"), rows("lyn_user_group_members"), rows("lyn_user_roles")} == {1, 1, 1}

    user = %{"id" => 7}
    assert Permissions.effective_permissions(user) == ["notes.read", "notes:*"]
    assert Permissions.allowed_all?(["notes.read", "notes:write"], user)
    refute Permissions.allowed_all?(["notes.read", "team.read"], user)
    refute Permissions.allowed_all?([], user)
    refute Permissions.allowed?("", user)
    assert [%{"sources" => ["group: Desk"]}, %{"sources" => ["direct assignment"]}] = Permissions.inspect_user(user)["roles"]

    assert :ok == Permissions.set_group_roles(desk["id"], [])
    assert :ok == Permissions.set_role_permissions(writes["id"], ["team.read"])
    assert Permissions.effective_permissions(user) == ["team.read"]
    assert :ok == Permissions.set_group_members(desk["id"], [8, 9, 9])
    assert Permissions.get_user_group(desk["id"])["memberIds"] == ["8", "9"]

    # Deleting takes it from everybody; the second time there is nothing to delete
    assert Permissions.delete_role(writes["id"])
    refute Permissions.delete_role(writes["id"])
    assert Permissions.effective_permissions(user) == []
    assert rows("lyn_user_roles") == 0
    assert Permissions.delete_user_group(desk["id"])
    refute Permissions.delete_user_group(desk["id"])
    assert rows("lyn_user_group_members") == 0
  end

  test "names are needed, not too long, and taken only once" do
    for name <- ["", " \n", nil, String.duplicate("é", 161)], do: assert(why(fn -> Permissions.create_role(name) end) =~ "Role name")
    role = Permissions.create_role("Editors")
    assert why(fn -> Permissions.create_role("editors") end) == "Role slug 'editors' already exists."
    other = Permissions.create_role("日本")
    assert other["slug"] == "日本"
    assert Permissions.create_role("Главный редактор")["slug"] == "главный-редактор"
    assert Permissions.create_role("!!!")["slug"] == "role"
    assert why(fn -> Permissions.update_role(other["id"], slug: "Editors") end) == "Role slug 'editors' already exists."
    assert %{"name" => "Editors 2", "slug" => "editors"} = Permissions.update_role(role["id"], name: "Editors 2", slug: "editors")
    # What two servers write at once is one that is taken, not a broken page
    Db.statement("CREATE TRIGGER late BEFORE INSERT ON lyn_roles BEGIN SELECT RAISE(ABORT, 'UNIQUE constraint failed: lyn_roles.slug'); END")
    assert why(fn -> Permissions.create_role("New") end) =~ "Somebody has just saved the same name"
    Db.statement("DROP TRIGGER late")
    Db.statement("CREATE TRIGGER full BEFORE INSERT ON lyn_roles BEGIN SELECT RAISE(ABORT, 'disk is full'); END")
    assert_raise Db.Error, fn -> Permissions.create_role("New") end
  end

  test "a permission of one's own is saved, changed and deleted, from the roles too" do
    for key <- ["", "a b", "-a", "é", "a\nb", "a\0", String.duplicate("a", 190)], do: assert(why(fn -> Permissions.save_custom_permission(key) end) =~ "Invalid permission key", inspect(key))
    refute Permissions.delete_custom_permission("tasks.delete")
    assert %{"key" => "tasks.delete", "label" => "Tasks Delete", "category" => "Tasks", "isCustom" => true} = Permissions.save_custom_permission(" Tasks.Delete ")
    assert %{"label" => "Remove"} = Permissions.save_custom_permission("tasks.delete", label: "Remove", group: "Work")
    assert [%{"key" => "tasks.delete", "label" => "Remove", "category" => "Work", "isCustom" => true}] = Permissions.discover_in_project(nil)
    role = Permissions.create_role("Cleaners", permissions: ["tasks.delete"])
    assert Permissions.delete_custom_permission("tasks.delete")
    refute Permissions.delete_custom_permission("tasks.delete")
    assert Permissions.get_role(role["id"])["permissions"] == []
  end

  test "code may say what is allowed, instead of the tables" do
    refute Permissions.active?()
    assert Permissions.effective_permissions() == []
    assert why(fn -> Permissions.define(" ") end) =~ "cannot be empty"
    Permissions.define("reports", description: "All of them")
    assert Permissions.active?()
    assert [%{"key" => "reports", "category" => "General", "description" => "All of them", "sources" => [%{"kind" => "custom"}]}] = Permissions.discover_in_project(nil)

    Permissions.reset()
    Permissions.grant(["Notes.*", "", "notes.*"])
    assert Permissions.active?()
    assert Permissions.effective_permissions() == ["notes.*"]
    assert Permissions.allowed?("team.read | notes.read")
    refute Permissions.allowed?("notes")
    assert Permissions.effective_permissions(%{"id" => 1}) == ["notes.*"]
    Permissions.clear_grant()
    refute Permissions.allowed?("notes.read")

    Permissions.resolve_using(fn user -> if user, do: ["A", nil, "a"] end)
    assert Permissions.active?()
    assert Permissions.effective_permissions(%{"id" => 1}) == ["a"]
    assert Permissions.effective_permissions(nil) == []

    # What a user carries counts too, and an odd list is none
    Permissions.reset()
    assert Permissions.effective_permissions(%{"id" => 1, "permissions" => ["X.y", 7]}) == ["x.y"]
    assert Permissions.effective_permissions(%{"id" => 1, "permissions" => "x"}) == []
    assert Permissions.effective_permissions("somebody") == []
    assert %{"user" => %{"id" => 5}, "roles" => [], "groups" => []} = Permissions.inspect_user(5)
    assert %{"roles" => []} = Permissions.inspect_user(%{"id" => 5, "role" => 7})
    Auth.login(%{"id" => 3, "permissions" => ["b"]})
    assert Permissions.active?()
    Auth.logout()
  end

  test "without the tables there is nothing, and nothing is lost by asking" do
    assert {Permissions.list_roles(), Permissions.list_user_groups(), Permissions.get_role(1), Permissions.get_user_group(1)} == {[], [], nil, nil}
    refute Permissions.delete_role(1)
    refute Permissions.delete_user_group(1)
    refute Permissions.has_tables?()
    Permissions.ensure_tables()
    assert Permissions.has_tables?()
    assert Enum.all?(Permissions.tables(), &(&1 in Lyn.Db.Schema.tables()))
    Db.reset()
    refute Permissions.has_tables?()
    Db.register("sqlite:" <> System.tmp_dir!())
    refute Permissions.has_tables?()
  end

  test "the catalog says where a project names each one" do
    dir =
      DevApp.folder(%{
        "lyn.json" => "{}",
        "ui/a.lynx" => """
        @permission "cards.see", label: "See", group: "Cards"
        def Card() do
          ok = Permissions.allowed?("cards.count")
          <Panel permission='panels.open'><b class={"x"} permission="cards.edit|cards.see">{if is_allowed("cards.flow"), do: ok}</b></Panel>
        end

        def Panel(children), do: <div>{children}</div>
        """
      })

    project = Project.from_dir(dir)
    assert %{errors: []} = Project.boot(project)
    found = Map.new(Permissions.discover_in_project(project), &{&1["key"], &1})
    kinds = fn key -> found[key]["sources"] |> Enum.map(&{&1["kind"], &1["line"]}) |> Enum.sort() end
    assert kinds.("cards.see") |> Enum.map(&elem(&1, 0)) == ["component_attr", "jsx_tag"]
    assert kinds.("cards.edit") == [{"jsx_tag", 4}]
    assert kinds.("panels.open") == [{"jsx_component", 4}]
    assert kinds.("cards.count") == [{"component_body", 3}]
    assert kinds.("cards.flow") == [{"jsx_flow", 4}]
    assert %{"label" => "See", "category" => "Cards", "isCustom" => false} = found["cards.see"]
  end
end
