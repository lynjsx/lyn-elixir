defmodule Lyn.DbAndOrmTest do
  use ExUnit.Case, async: false

  alias Lyn.Db
  alias Lyn.Db.{Migrator, Model, ModelQuery, Query, Relation, Schema, Table}

  defmodule TestUser do
    use Lyn.Db.Model,
      table: "orm_users",
      fillable: ["name", "email", "meta", "is_admin"],
      hidden: ["secret_note"],
      casts: %{"is_admin" => :bool, "meta" => :json},
      timestamps: true,
      soft_deletes: true,
      relations: %{
        "posts" => {:has_many, Lyn.DbAndOrmTest.TestPost, foreign_key: "user_id"},
        "profile" => {:has_one, Lyn.DbAndOrmTest.TestProfile, foreign_key: "user_id"},
        "roles" => {:belongs_to_many, Lyn.DbAndOrmTest.TestRole, "orm_role_user", foreign_pivot_key: "user_id", related_pivot_key: "role_id"}
      }
  end

  defmodule TestPost do
    use Lyn.Db.Model,
      table: "orm_posts",
      fillable: ["user_id", "title", "views"],
      casts: %{"views" => :int},
      timestamps: true,
      relations: %{
        "author" => {:belongs_to, Lyn.DbAndOrmTest.TestUser, foreign_key: "user_id"}
      }
  end

  defmodule TestProfile do
    use Lyn.Db.Model,
      table: "orm_profiles",
      fillable: ["user_id", "bio"],
      timestamps: false
  end

  defmodule TestRole do
    use Lyn.Db.Model,
      table: "orm_roles",
      fillable: ["name"],
      timestamps: false
  end

  setup do
    Db.disconnect()
    Db.connect("sqlite::memory:")
    on_exit(fn -> Db.disconnect() end)
    :ok
  end

  describe "Db & SqlitePort" do
    test "executes prepared statements, rejects NUL bytes, supports nested savepoints and after_commit" do
      Schema.create("items", fn t ->
        t |> Table.id() |> Table.string("name") |> Table.integer("qty") |> Table.default(0)
      end)

      assert_raise ArgumentError, ~r/NUL/, fn ->
        Db.statement("INSERT INTO items (name) VALUES (?)", ["bad\0byte"])
      end

      assert_raise ArgumentError, ~r/Invalid SQL identifier/, fn ->
        Db.quote_identifier!("users; DROP TABLE items--")
      end

      test_pid = self()

      Db.transaction(fn ->
        Db.table("items") |> Query.insert(%{"name" => "outer", "qty" => 1})
        Db.after_commit(fn -> send(test_pid, :committed) end)

        assert_raise RuntimeError, "inner fail", fn ->
          Db.transaction(fn ->
            Db.table("items") |> Query.insert(%{"name" => "inner", "qty" => 2})
            raise "inner fail"
          end)
        end
      end)

      assert_received :committed
      rows = Db.table("items") |> Query.get()
      assert length(rows) == 1
      assert hd(rows)["name"] == "outer"
    end
  end

  describe "Query Builder" do
    test "supports where, where_in, paginate, upsert, increment/decrement" do
      Schema.create("products", fn t ->
        t
        |> Table.id()
        |> Table.string("sku")
        |> Table.unique_col()
        |> Table.string("name")
        |> Table.integer("price")
        |> Table.integer("stock")
        |> Table.default(0)
      end)

      for i <- 1..15 do
        Db.table("products")
        |> Query.insert(%{"sku" => "SKU-#{i}", "name" => "Item #{i}", "price" => i * 10, "stock" => 10})
      end

      assert Db.table("products") |> Query.count() == 15
      assert Db.table("products") |> Query.where("price", ">=", 100) |> Query.count() == 6
      assert Db.table("products") |> Query.where_in("sku", ["SKU-1", "SKU-2"]) |> Query.count() == 2

      page = Db.table("products") |> Query.order_by("id", "ASC") |> Query.paginate(5, 2)
      assert length(page["items"]) == 5
      assert page["total"] == 15
      assert page["lastPage"] == 3
      assert hd(page["items"])["sku"] == "SKU-6"

      Db.table("products") |> Query.where("sku", "SKU-1") |> Query.increment("stock", 5)
      assert (Db.table("products") |> Query.where("sku", "SKU-1") |> Query.value("stock")) == 15

      Db.table("products") |> Query.where("sku", "SKU-1") |> Query.decrement("stock", 3)
      assert (Db.table("products") |> Query.where("sku", "SKU-1") |> Query.value("stock")) == 12

      Db.table("products") |> Query.upsert([%{"sku" => "SKU-1", "name" => "Item 1 Up", "price" => 99, "stock" => 20}], ["sku"], ["name", "price"])
      assert (Db.table("products") |> Query.where("sku", "SKU-1") |> Query.value("name")) == "Item 1 Up"
    end
  end

  describe "Migrator" do
    test "runs .sql and .exs migrations, tracks batches, rolls back, and reports status" do
      dir = Path.join(System.tmp_dir!(), "lyn_mig_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)

      File.write!(Path.join(dir, "2026_01_01_000001_create_notes.sql"), """
      -- up
      CREATE TABLE notes (id INTEGER PRIMARY KEY AUTOINCREMENT, body TEXT NOT NULL);
      -- down
      DROP TABLE IF EXISTS notes;
      """)

      File.write!(Path.join(dir, "2026_01_01_000002_create_tags.exs"), """
      %{
        up: fn ->
          Lyn.Db.Schema.create("tags", fn t ->
            t |> Lyn.Db.Table.id() |> Lyn.Db.Table.string("label")
          end)
        end,
        down: fn ->
          Lyn.Db.Schema.drop_if_exists("tags")
        end
      }
      """)

      mig = Migrator.new(dir)
      ran = Migrator.migrate(mig)
      assert length(ran) == 2
      assert Schema.has_table?("notes")
      assert Schema.has_table?("tags")

      status = Migrator.status(mig)
      assert Enum.all?(status, &(&1["status"] == "ran"))

      rolled = Migrator.rollback(mig, 1)
      assert length(rolled) == 2
      refute Schema.has_table?("notes")
      refute Schema.has_table?("tags")
    end
  end

  describe "Model ORM" do
    test "mass assignment fail-closed, casts, hidden, dirty tracking, soft deletes, relations & eager loading" do
      Schema.create("orm_users", fn t ->
        t
        |> Table.id()
        |> Table.string("name")
        |> Table.string("email")
        |> Table.text("meta")
        |> Table.nullable()
        |> Table.boolean("is_admin")
        |> Table.default(false)
        |> Table.string("secret_note")
        |> Table.nullable()
        |> Table.timestamps()
        |> Table.timestamp("deleted_at")
        |> Table.nullable()
      end)

      Schema.create("orm_posts", fn t ->
        t |> Table.id() |> Table.integer("user_id") |> Table.string("title") |> Table.integer("views") |> Table.default(0) |> Table.timestamps()
      end)

      Schema.create("orm_profiles", fn t ->
        t |> Table.id() |> Table.integer("user_id") |> Table.string("bio")
      end)

      Schema.create("orm_roles", fn t ->
        t |> Table.id() |> Table.string("name")
      end)

      Schema.create("orm_role_user", fn t ->
        t |> Table.integer("user_id") |> Table.integer("role_id")
      end)

      u = TestUser.create!(%{"name" => "Ada", "email" => "ada@ex.com", "is_admin" => true, "meta" => %{"tier" => "pro"}, "secret_note" => "HACKED"})
      assert u.attributes["name"] == "Ada"
      assert u.attributes["is_admin"] === true
      assert u.attributes["meta"] == %{"tier" => "pro"}
      assert is_nil(u.attributes["secret_note"])
      refute Map.has_key?(Model.to_map(u), "secret_note")

      u2 = Model.set_attribute(u, "name", "Ada Lovelace")
      assert Model.dirty?(u2, "name")
      u3 = Model.save!(u2)
      refute Model.dirty?(u3)
      assert TestUser.find(u3.attributes["id"]).attributes["name"] == "Ada Lovelace"

      _prof = TestProfile.create!(%{"user_id" => u.attributes["id"], "bio" => "Pioneer"})
      _p1 = TestPost.create!(%{"user_id" => u.attributes["id"], "title" => "First", "views" => 10})
      _p2 = TestPost.create!(%{"user_id" => u.attributes["id"], "title" => "Second", "views" => 25})
      r1 = TestRole.create!(%{"name" => "editor"})
      r2 = TestRole.create!(%{"name" => "admin"})

      roles_rel = TestUser.relation!(u, "roles")
      Relation.attach(roles_rel, r1.attributes["id"])
      Relation.sync(roles_rel, [r1.attributes["id"], r2.attributes["id"]])

      [loaded] = TestUser.with(["posts", "profile", "roles"]) |> ModelQuery.get()
      assert length(loaded.relations["posts"]) == 2
      assert loaded.relations["profile"].attributes["bio"] == "Pioneer"
      assert length(loaded.relations["roles"]) == 2

      Model.delete!(u3)
      assert TestUser.find(u3.attributes["id"]) == nil
      assert length(TestUser.with_trashed() |> ModelQuery.get()) == 1
      Model.restore!(u3)
      assert TestUser.find(u3.attributes["id"]) != nil

      assert_raise Lyn.Runtime.RpcError, ~r/not found/, fn -> TestUser.find_or_fail!(999_999) end
    end
  end
end
