defmodule Lyn.ModelsAndQueriesTest do
  @moduledoc "What queries and models give back, against a real SQLite database."
  use ExUnit.Case, async: false

  alias Lyn.Db
  alias Lyn.Db.{Model, ModelQuery, Query, Relation, Schema, Table}

  defmodule Author do
    use Lyn.Db.Model,
      fillable: ["name", "meta", "active", "rating", "visits", "slug"],
      hidden: ["secret", "books"],
      casts: %{"meta" => :json, "active" => :boolean, "rating" => :float, "visits" => :integer, "slug" => :string},
      soft_deletes: true,
      relations: %{
        books: {:has_many, Lyn.ModelsAndQueriesTest.Book, []},
        profile: {:has_one, Lyn.ModelsAndQueriesTest.Profile, []},
        tags: {:belongs_to_many, Lyn.ModelsAndQueriesTest.Tag, "author_tags", []}
      }
  end

  defmodule Book do
    use Lyn.Db.Model, guarded: ["id"], timestamps: false, relations: %{author: {:belongs_to, Lyn.ModelsAndQueriesTest.Author, []}}
  end

  defmodule Profile do
    use Lyn.Db.Model, guarded: [], timestamps: false, relations: %{author: {:belongs_to, Lyn.ModelsAndQueriesTest.Author, [foreign_key: :author_id, owner_key: :id]}}
  end

  defmodule Tag do
    use Lyn.Db.Model, guarded: [], timestamps: false
  end

  defmodule Closed do
    use Lyn.Db.Model, table: "tags"
  end

  setup do
    Db.reset()
    on_exit(&Db.reset/0)
    Db.connect("sqlite::memory:")

    Schema.create("authors", fn t ->
      t = t |> Table.id() |> Table.string("name") |> Table.string("slug", 40) |> Table.unique("slug")
      Enum.reduce(~w(meta active rating visits secret created_at updated_at deleted_at), t, &(Table.string(&2, &1) |> then(fn t -> Table.nullable(t) end)))
    end)

    Schema.create("books", fn t -> t |> Table.id() |> Table.integer("author_id") |> Table.nullable() |> Table.string("title") |> Table.integer("pages") end)
    Schema.create("profiles", fn t -> t |> Table.id() |> Table.integer("author_id") |> Table.string("bio") end)
    Schema.create("tags", fn t -> t |> Table.id() |> Table.string("label") end)
    Schema.create("author_tags", fn t -> t |> Table.integer("author_id") |> Table.integer("tag_id") |> Table.string("note") |> Table.nullable() end)
    :ok
  end

  defp books do
    for {author, title, pages} <- [{1, "A", 10}, {1, "B", 20}, {2, "C", 30}, {nil, "D", 40}], do: Db.table("books") |> Query.insert(%{"author_id" => author, "title" => title, "pages" => pages})
    Db.table("books")
  end

  defp titles(q), do: q |> Query.order_by("title") |> Query.pluck("title") |> Enum.join()

  test "conditions" do
    q = books()

    for {found, q} <- [
          {"AB", Query.where(q, "author_id", 1)},
          {"CD", Query.where(q, :pages, ">", 20)},
          {"D", Query.where(q, "author_id", nil)},
          {"ABC", Query.where(q, "author_id", "!=", nil)},
          {"ABC", Query.where_not_null(q, "author_id")},
          {"AD", q |> Query.where("title", "A") |> Query.or_where("title", "D")},
          {"ACD", q |> Query.where("title", "A") |> Query.or_where("pages", ">=", 30)},
          {"B", q |> Query.where("author_id", 1) |> Query.where(fn q -> q |> Query.where("title", "B") |> Query.or_where("title", "C") end)},
          {"ABC", q |> Query.where("title", "C") |> Query.or_where(fn q -> q |> Query.where("author_id", 1) |> Query.where("pages", "<", 25) end)},
          {"ABCD", Query.where(q, fn q -> q end)},
          {"AC", Query.where_in(q, "title", ["A", "C", "x"])},
          {"BD", Query.where_not_in(q, "title", ["A", "C"])},
          {"", Query.where_in(q, "title", [])},
          {"ABCD", Query.where_not_in(q, "title", [])},
          {"ABD", q |> Query.where("author_id", 1) |> Query.where_null("author_id", boolean: "or")},
          {"BC", q |> Query.order_by("title") |> Query.limit(2) |> Query.offset(1)},
          {"D", q |> Query.order_by("title") |> Query.offset(3)},
          {"B", Query.where(q, "title", "like", "b")}
        ] do
      assert {found, titles(q)} == {found, found}
    end

    for {why, f} <- [
          {"operator", fn -> Query.where(q, "a", "; DROP", 1) end},
          {"where_in", fn -> Query.where(q, "a", [1]) end},
          {"boolean", fn -> Query.where(q, "a", "=", 1, "XOR") end},
          {"ASC or DESC", fn -> Query.order_by(q, "a", "up") end},
          {"limit", fn -> Query.limit(q, -1) end},
          {"offset", fn -> Query.offset(q, "2") end},
          {"JOIN type", fn -> Query.join(q, "b", "a", "=", "b", "FULL") end},
          {"JOIN operator", fn -> Query.join(q, "b", "a", "or 1=1", "b") end}
        ] do
      assert_raise ArgumentError, ~r/#{why}/, f
    end
  end

  test "joins, groups and counts" do
    q = books()
    Db.table("authors") |> Query.insert([%{"name" => "Ada", "slug" => "ada"}, %{"name" => "Bo", "slug" => "bo"}, %{"name" => "Cy", "slug" => "cy"}])
    joined = Db.table("authors") |> Query.join("books", "books.author_id", "=", "authors.id")
    assert joined |> Query.select(["name", "title"]) |> Query.order_by("title") |> Query.get() |> Enum.map(&(&1["name"] <> &1["title"])) == ["AdaA", "AdaB", "BoC"]
    assert Query.count(joined) == 3
    left = Db.table("authors") |> Query.left_join("books", "books.author_id", "=", "authors.id")
    assert Query.count(left) == 4
    assert left |> Query.where_null("title") |> Query.value("name") == "Cy"

    by = Query.group_by(q, "author_id")
    assert Query.count(by) == 3
    assert by |> Query.select("author_id") |> Query.order_by("author_id", :desc) |> Query.pluck("author_id") == [2, 1, nil]
    assert q |> Query.select(:author_id) |> Query.distinct() |> Query.count() == 3
    assert Query.count(q, "author_id") == 3
    assert Query.exists?(q) and not Query.exists?(Query.where(q, "title", "Z"))
    assert Query.value(Query.where(q, "title", "Z"), "pages") == nil
    assert Query.pluck(q, "pages", "title") == %{"A" => 10, "B" => 20, "C" => 30, "D" => 40}
    assert Query.find(q, 2)["title"] == "B"

    assert %{"items" => [%{"title" => "C"}], "total" => 4, "page" => 3, "perPage" => 1, "lastPage" => 4, "hasMore" => true} = Query.paginate(q, 1, 3)
    assert %{"items" => [_, _, _, _], "page" => 1, "perPage" => 15, "lastPage" => 1, "hasMore" => false} = Query.paginate(q)
  end

  test "locks are written for the databases that have them" do
    q = Db.table("books")
    assert {sql, []} = q |> Query.lock_for_update() |> Query.to_sql()
    assert sql == ~s(SELECT * FROM "books")
    assert Query.shared_lock(q).lock_mode == :share
  end

  test "writes" do
    q = books()
    assert q |> Query.where("author_id", 1) |> Query.increment("pages", 5) == 2
    assert q |> Query.where("title", "D") |> Query.decrement("pages") == 1
    assert Query.pluck(q, "pages") == [15, 25, 30, 39]
    assert {Query.update(q, %{}), Query.insert(q, []), Query.upsert(q, [], ["id"])} == {0, 0, 0}

    assert Query.upsert(q, %{"id" => 1, "title" => "A2", "pages" => 1}, ["id"]) == 1
    assert Query.upsert(q, [%{id: 2, title: "B2", pages: 2}, %{id: 9, title: "I", pages: 9}], [:id], [:pages]) == 2
    assert Query.pluck(q, "title", "id") == %{1 => "A2", 2 => "B", 3 => "C", 4 => "D", 9 => "I"}
    assert Query.find(q, 2)["pages"] == 2
    assert Query.upsert(q, %{"id" => 3, "title" => "other", "pages" => 0}, ["id"], []) == 0
    assert Query.find(q, 3)["title"] == "C"
    assert Query.delete(Query.where_in(q, "id", [1, 2])) == 2
  end

  test "a write refuses what it would leave out: limit, offset, join, group_by" do
    q = books() |> Query.where("pages", "<", 40)

    parts = %{
      "limit" => &Query.limit(&1, 1),
      "offset" => &Query.offset(&1, 1),
      "join" => &Query.join(&1, "authors", "authors.id", "=", "books.author_id"),
      "group_by" => &Query.group_by(&1, "author_id")
    }

    writes = %{
      "update" => &Query.update(&1, %{"pages" => 9}),
      "increment" => &Query.increment(&1, "pages"),
      "decrement" => &Query.decrement(&1, "pages"),
      "delete" => &Query.delete/1
    }

    for {part, add} <- parts, {name, write} <- writes do
      assert_raise ArgumentError, ~r/^#{name} can't follow #{part}, .*where_in/, fn -> q |> add.() |> write.() end
      assert Query.pluck(Query.order_by(q, "id"), "pages") == [10, 20, 30], "#{name} after #{part} changed nothing"
    end

    for name <- ~w(a b c), do: Author.create!(%{"name" => name, "slug" => name})
    authors = Author.where("name", "!=", "x")

    for add <- [&ModelQuery.limit(&1, 1), &ModelQuery.offset(&1, 1)],
        write <- [&ModelQuery.update(&1, %{"name" => "z"}), &ModelQuery.delete/1, &ModelQuery.force_delete/1] do
      assert_raise ArgumentError, ~r/can't follow (limit|offset)/, fn -> authors |> add.() |> write.() end
      assert authors |> ModelQuery.order_by("id") |> ModelQuery.pluck("name") == ~w(a b c)
    end

    # The way the error names, and an order alone
    ids = q |> Query.order_by("id") |> Query.limit(1) |> Query.pluck("id")
    assert Db.table("books") |> Query.where_in("id", ids) |> Query.delete() == 1
    assert q |> Query.order_by("id") |> Query.update(%{"pages" => 7}) == 2
    assert ModelQuery.delete(authors) == 3
  end

  test "values come back as their casts say, and unfillable ones aren't taken" do
    ada = Author.create!(%{"name" => "Ada", "slug" => 7, "meta" => %{"a" => [1]}, "active" => "off", "rating" => "4.5x", "visits" => " 12 ", "secret" => "s"})
    assert %{"slug" => "7", "active" => false, "rating" => 4.5, "visits" => 12, "meta" => %{"a" => [1]}, "id" => 1} = ada.attributes
    refute Map.has_key?(ada.attributes, "secret")
    Db.table("authors") |> Query.update(%{"secret" => "s"})
    assert Author.find(1).attributes["meta"] == %{"a" => [1]}
    assert (Db.table("authors") |> Query.value("active") |> to_string()) == "0"
    refute Map.has_key?(Model.to_map(Author.find(1)), "secret")

    for {field, given, kept} <- [{"visits", 2.9, 2}, {"visits", "x", 0}, {"visits", [], 0}, {"rating", 3, 3.0}, {"rating", "x", 0.0}, {"rating", nil, nil}, {"rating", [], 0.0}, {"active", 0, false}, {"active", "yes", true}, {"active", [], true}, {"meta", "{bad", []}, {"meta", "[2]", [2]}, {"meta", 5, []}] do
      assert {field, given, kept} == {field, given, Model.get_attribute(Model.set_attribute(ada, field, given), field)}
    end

    assert_raise RuntimeError, ~r/Mass assignment is disabled on .*Closed/, fn -> Closed.create!(%{"label" => "x"}) end
    assert Closed.new().attributes == %{}
    assert Model.fillable?(Book, "title") and not Model.fillable?(Book, " ID ") and not Model.fillable?(Book, "a b")
    assert Enum.map(~w(Category Box Church Author Key), &Model.pluralize_snake/1) == ~w(categories boxes churches authors keys)
  end

  test "saving writes what changed" do
    book = Book.create!(%{"title" => "A", "pages" => 1})
    refute Model.dirty?(book)
    changed = Model.set_attribute(book, "pages", 2)
    assert Model.dirty?(changed) and Model.dirty?(changed, :pages) and not Model.dirty?(changed, "title")
    assert Model.save!(book) == book
    assert Model.save!(changed).original["pages"] == 2
    assert Model.update!(book, %{"title" => "B"}).attributes["title"] == "B"
    assert Book.find(1).attributes["title"] == "B"
    assert Model.delete!(book).exists == false
    assert Book.find(1) == nil
    assert_raise Lyn.Runtime.RpcError, "Book not found", fn -> Book.find_or_fail!(1) end
  end

  test "found or made" do
    a = Author.first_or_create!(%{"slug" => "ada"}, %{"name" => "Ada"})
    assert Author.first_or_create!(%{"slug" => "ada"}).attributes["name"] == "Ada"
    assert Author.update_or_create!(%{"slug" => "ada"}, %{"name" => "Ada L."}).attributes["id"] == a.attributes["id"]
    assert Author.update_or_create!(%{"slug" => "bo"}, %{"name" => "Bo"}).attributes["id"] == 2
    # A deleted one has the slug: nothing is found, and it can't be made
    Model.delete!(Author.find(2))
    assert_raise Db.Error, ~r/UNIQUE/, fn -> Author.first_or_create!(%{"slug" => "bo"}, %{"name" => "B"}) end
    assert_raise Db.Error, ~r/NOT NULL/, fn -> Author.first_or_create!(%{"slug" => "cy"}) end
  end

  test "deleted rows stay out of every query until they are asked for" do
    [ada, bo, cy] = for n <- ~w(Ada Bo Cy), do: Author.create!(%{"name" => n, "slug" => n})
    assert Model.trashed?(Model.delete!(ada)) and not Model.trashed?(bo)
    names = fn q -> q |> ModelQuery.order_by("name") |> ModelQuery.pluck("name") |> Enum.join() end
    assert names.(Author.query()) == "BoCy"
    assert names.(Author.with_trashed()) == "AdaBoCy"
    assert names.(Author.only_trashed()) == "Ada"
    # also beside an OR
    assert names.(Author.where("name", "Ada") |> ModelQuery.or_where("name", "Bo")) == "Bo"
    assert names.(Author.where("name", "=", "Bo") |> ModelQuery.or_where("name", "like", "A%")) == "Bo"
    assert names.(Author.only_trashed() |> ModelQuery.where("name", "Bo") |> ModelQuery.or_where("name", "Ada")) == "Ada"
    assert Author.query() |> ModelQuery.where("name", "Ada") |> ModelQuery.or_where("name", "Bo") |> ModelQuery.delete() == 1
    assert names.(Author.query()) == "Cy"

    refute Model.trashed?(Model.restore!(Author.with_trashed() |> ModelQuery.find(1)))
    assert names.(Author.query()) == "AdaCy"
    refute Model.force_delete!(cy).exists
    assert Author.with_trashed() |> ModelQuery.where("name", "Bo") |> ModelQuery.force_delete() == 1
    assert names.(Author.with_trashed()) == "Ada"
    assert Book.query() |> ModelQuery.delete() == 0
  end

  test "emptying the trash deletes only the rows in it" do
    for name <- ~w(a b c), do: Author.create!(%{"name" => name, "slug" => name})
    assert Author.where("name", "a") |> ModelQuery.delete() == 1
    assert Author.only_trashed() |> ModelQuery.or_where("name", "b") |> ModelQuery.or_where("name", "a") |> ModelQuery.force_delete() == 1
    assert Db.table("authors") |> Query.order_by("id") |> Query.pluck("name") == ~w(b c)
    assert Author.only_trashed() |> ModelQuery.force_delete() == 0
    assert Author.where("name", "b") |> ModelQuery.force_delete() == 1
  end

  test "queries of a model" do
    for {n, day} <- [{"Ada", 3}, {"Bo", 1}, {"Cy", 2}], do: Author.create!(%{"name" => n, "slug" => n, "visits" => day}) |> Model.set_attribute("created_at", "2026-01-0#{day}") |> Model.save!()
    names = fn q -> q |> ModelQuery.get() |> Enum.map_join(&Model.get_attribute(&1, :name)) end
    q = Author.query()
    assert names.(ModelQuery.latest(q)) == "AdaCyBo"
    assert names.(ModelQuery.oldest(q)) == "BoCyAda"
    assert names.(q |> ModelQuery.latest("name") |> ModelQuery.limit(2) |> ModelQuery.offset(1)) == "BoAda"
    assert names.(ModelQuery.where_not_in(q, "name", ["Bo"])) == "AdaCy"
    assert names.(ModelQuery.where_in(q, "name", ["Bo"])) == "Bo"
    assert names.(ModelQuery.where_not_null(q, "secret")) == ""
    assert names.(ModelQuery.where_null(q, "secret")) == "AdaBoCy"
    assert names.(ModelQuery.where(q, fn q -> q |> Query.where("name", "Cy") |> Query.or_where("name", "Bo") end)) == "BoCy"
    assert q |> ModelQuery.select(["name"]) |> ModelQuery.distinct() |> ModelQuery.count() == 3
    assert ModelQuery.exists?(q) and length(Author.all()) == 3
    assert q |> ModelQuery.where("name", "Cy") |> ModelQuery.value("slug") == "Cy"
    assert ModelQuery.pluck(q, "slug", "name")["Bo"] == "Bo"
    assert %{"items" => [%Model{}], "total" => 3, "hasMore" => true} = ModelQuery.paginate(q, 1, 2)
    assert q |> ModelQuery.where("visits", ">", 1) |> ModelQuery.update(%{"meta" => "{}"}) == 2
  end

  test "relations, read one by one and at once" do
    [ada, bo, _] = for n <- ~w(Ada Bo Cy), do: Author.create!(%{"name" => n, "slug" => n})
    books()
    Profile.create!(%{"author_id" => 1, "bio" => "Counts"})
    [x, y, _] = for l <- ~w(x y z), do: Tag.create!(%{"label" => l})
    tags = Author.relation!(ada, :tags)
    assert Relation.attach(tags, [x.attributes["id"], y.attributes["id"]], %{note: "n"}) == :ok
    assert Relation.attach(tags, 1) == :ok
    assert Db.table("author_tags") |> Query.pluck("note") == ["n", "n"]

    labels = fn list, key -> Enum.map_join(list, &Model.get_attribute(&1, key)) end
    assert labels.(Model.get_attribute(ada, "books"), "title") == "AB"
    assert Model.get_attribute(ada, "profile").attributes["bio"] == "Counts"
    assert Model.get_attribute(bo, "profile") == nil
    assert labels.(Relation.get_results(tags), "label") == "xy"
    assert Relation.get_results(Author.relation!(bo, "tags")) == []
    assert Model.get_attribute(Book.find(3), "author").attributes["name"] == "Bo"
    assert Model.get_attribute(Book.find(4), "author") == nil
    assert Model.get_attribute(ada, "nothing") == nil
    for r <- ["books", "tags"], do: assert(Model.get_attribute(Author.new(), r) == [])
    assert Model.get_attribute(Author.new(), "profile") == nil
    assert_raise ArgumentError, ~r/Unknown relation 'pets'/, fn -> Author.with("pets") |> ModelQuery.get() end

    [a, b, c] = Author.with(["books.author", "profile", "tags"]) |> ModelQuery.order_by("id") |> ModelQuery.get()
    assert Enum.map([a, b, c], &labels.(&1.relations["books"], "title")) == ["AB", "C", ""]
    assert hd(a.relations["books"]).relations["author"].attributes["name"] == "Ada"
    assert Enum.map([a, b], & &1.relations["profile"]) |> Enum.map(&(&1 && &1.attributes["bio"])) == ["Counts", nil]
    assert Enum.map([a, b, c], &labels.(&1.relations["tags"], "label")) == ["xy", "", ""]
    assert Model.get_attribute(a, "tags") == a.relations["tags"]
    assert %{"profile" => %{"bio" => "Counts"}, "tags" => [%{"label" => "x"}, _]} = map = Model.to_map(a)
    refute Map.has_key?(map, "books")
    assert Book.where("title", "D") |> ModelQuery.with("author") |> ModelQuery.first() |> then(& &1.relations) == %{"author" => nil}
    assert Author.where("name", "Zed") |> ModelQuery.with("books") |> ModelQuery.get() == []

    assert Relation.detach(tags, 1) == 1
    assert Relation.sync(tags, [2, 3]) == :ok
    assert labels.(Relation.get_results(tags), "label") == "yz"
    assert Relation.detach(tags) == 2
  end
end
