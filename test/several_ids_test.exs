defmodule Lyn.SeveralIdsTest do
  @moduledoc "A users table whose accounts are found by another column than `id`, and that has a column `id` too."
  use ExUnit.Case, async: false

  import Lyn.Test.FullApp

  alias Lyn.{Auth, Db, Permissions}

  test "each account is the one of the configured column, in what is shown and in what it may do" do
    {_dir, _app, client} = make(%{"lyn.json" => "{}"})
    Db.connect("sqlite::memory:")
    Db.exec_raw("CREATE TABLE users (uid INTEGER, id INTEGER, name TEXT); INSERT INTO users VALUES (1, 2, 'Ada'), (2, 1, 'Bo'), (NULL, 1, 'Nobody'), (3, NULL, 'Cy')")
    Auth.configure(id_column: "uid")
    role = Permissions.create_role("Writers", permissions: ["notes.write"])
    Permissions.assign_role_to_user(1, role["id"])

    # The one without an id of its own is nobody, and has not the id of another
    assert Enum.map(Auth.impersonatable_accounts(), &{&1["id"], &1["name"]}) == [{1, "Ada"}, {2, "Bo"}, {3, "Cy"}]
    assert %{"accounts" => shown} = studio(client, "impersonation")
    assert Enum.map(shown, &{&1["id"], &1["name"]}) == [{1, "Ada"}, {2, "Bo"}, {3, "Cy"}]
    assert {Auth.find_account(1)["name"], Auth.find_account(2)["name"], Auth.find_account("1.0"), Auth.find_account(9)} == {"Ada", "Bo", nil, nil}

    may = fn row ->
      Permissions.clear_cache()
      "notes.write" in Permissions.effective_permissions(row)
    end

    assert Enum.map(Db.select("SELECT * FROM users"), &{&1["name"], may.(&1)}) == [{"Ada", true}, {"Bo", false}, {"Nobody", false}, {"Cy", false}]
    assert Enum.map(Auth.impersonatable_accounts(), &{&1["name"], may.(&1)}) == [{"Ada", true}, {"Bo", false}, {"Cy", false}]
    assert {Permissions.inspect_user(1)["permissions"], Permissions.inspect_user(2)["permissions"]} == {["notes.write"], []}
    assert %{"currentUser" => %{"id" => 2, "name" => "Bo"}} = studio(client, "impersonation/start", %{"id" => 2})
  end
end
