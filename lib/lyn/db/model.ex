defmodule Lyn.Db.Relation do
  @moduledoc """
  ActiveRecord relationship descriptor supporting `has_one`, `has_many`, `belongs_to`,
  `belongs_to_many`, N+1-free batched eager loading, and pivot `attach`/`detach`/`sync`.
  """

  alias Lyn.Db
  alias Lyn.Db.Query

  defstruct type: nil,
            parent_module: nil,
            parent_record: nil,
            related_module: nil,
            foreign_key: nil,
            local_key: nil,
            pivot_table: nil,
            foreign_pivot_key: nil,
            related_pivot_key: nil

  def get_results(%__MODULE__{type: :has_one} = rel) do
    val = Map.get(rel.parent_record.attributes, rel.local_key)
    if is_nil(val), do: nil, else: rel.related_module.query() |> Lyn.Db.ModelQuery.where(rel.foreign_key, val) |> Lyn.Db.ModelQuery.first()
  end

  def get_results(%__MODULE__{type: :has_many} = rel) do
    val = Map.get(rel.parent_record.attributes, rel.local_key)
    if is_nil(val), do: [], else: rel.related_module.query() |> Lyn.Db.ModelQuery.where(rel.foreign_key, val) |> Lyn.Db.ModelQuery.get()
  end

  def get_results(%__MODULE__{type: :belongs_to} = rel) do
    val = Map.get(rel.parent_record.attributes, rel.foreign_key)
    if is_nil(val), do: nil, else: rel.related_module.query() |> Lyn.Db.ModelQuery.where(rel.local_key, val) |> Lyn.Db.ModelQuery.first()
  end

  def get_results(%__MODULE__{type: :belongs_to_many} = rel) do
    parent_id = Map.get(rel.parent_record.attributes, rel.local_key)

    if is_nil(parent_id) do
      []
    else
      conn = rel.related_module.__lyn_model_meta__().connection

      ids =
        Db.table(rel.pivot_table, conn)
        |> Query.where(rel.foreign_pivot_key, parent_id)
        |> Query.pluck(rel.related_pivot_key)

      if ids == [] do
        []
      else
        rel.related_module.query()
        |> Lyn.Db.ModelQuery.where_in(rel.related_module.__lyn_model_meta__().primary_key, ids)
        |> Lyn.Db.ModelQuery.get()
      end
    end
  end

  def eager_load([], _rel, _rel_name, _nested), do: []

  def eager_load(parents, %__MODULE__{type: type} = rel, rel_name, nested)
      when type in [:has_one, :has_many] do
    keys =
      parents
      |> Enum.map(&Map.get(&1.attributes, rel.local_key))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    children =
      if keys == [] do
        []
      else
        q = rel.related_module.query() |> Lyn.Db.ModelQuery.where_in(rel.foreign_key, keys)
        q = if nested != [], do: Lyn.Db.ModelQuery.with(q, nested), else: q
        Lyn.Db.ModelQuery.get(q)
      end

    grouped = Enum.group_by(children, &to_string(Map.get(&1.attributes, rel.foreign_key)))

    Enum.map(parents, fn p ->
      k = to_string(Map.get(p.attributes, rel.local_key))
      list = Map.get(grouped, k, [])
      val = if type == :has_one, do: List.first(list), else: list
      %{p | relations: Map.put(p.relations, rel_name, val)}
    end)
  end

  def eager_load(parents, %__MODULE__{type: :belongs_to} = rel, rel_name, nested) do
    keys =
      parents
      |> Enum.map(&Map.get(&1.attributes, rel.foreign_key))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    related =
      if keys == [] do
        []
      else
        q = rel.related_module.query() |> Lyn.Db.ModelQuery.where_in(rel.local_key, keys)
        q = if nested != [], do: Lyn.Db.ModelQuery.with(q, nested), else: q
        Lyn.Db.ModelQuery.get(q)
      end

    by_key = Map.new(related, fn r -> {to_string(Map.get(r.attributes, rel.local_key)), r} end)

    Enum.map(parents, fn p ->
      k = to_string(Map.get(p.attributes, rel.foreign_key))
      %{p | relations: Map.put(p.relations, rel_name, Map.get(by_key, k))}
    end)
  end

  def eager_load(parents, %__MODULE__{type: :belongs_to_many} = rel, rel_name, nested) do
    parent_ids =
      parents
      |> Enum.map(&Map.get(&1.attributes, rel.local_key))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    conn = rel.related_module.__lyn_model_meta__().connection
    rel_pk = rel.related_module.__lyn_model_meta__().primary_key

    pivots =
      if parent_ids == [] do
        []
      else
        Db.table(rel.pivot_table, conn)
        |> Query.where_in(rel.foreign_pivot_key, parent_ids)
        |> Query.get()
      end

    rel_ids = pivots |> Enum.map(& &1[rel.related_pivot_key]) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    related =
      if rel_ids == [] do
        []
      else
        q = rel.related_module.query() |> Lyn.Db.ModelQuery.where_in(rel_pk, rel_ids)
        q = if nested != [], do: Lyn.Db.ModelQuery.with(q, nested), else: q
        Lyn.Db.ModelQuery.get(q)
      end

    by_id = Map.new(related, fn r -> {to_string(Map.get(r.attributes, rel_pk)), r} end)

    grouped =
      Enum.reduce(pivots, %{}, fn row, acc ->
        pk = to_string(row[rel.foreign_pivot_key])
        rk = to_string(row[rel.related_pivot_key])

        case Map.get(by_id, rk) do
          nil -> acc
          item -> Map.update(acc, pk, [item], &(&1 ++ [item]))
        end
      end)

    Enum.map(parents, fn p ->
      pk = to_string(Map.get(p.attributes, rel.local_key))
      %{p | relations: Map.put(p.relations, rel_name, Map.get(grouped, pk, []))}
    end)
  end

  def attach(%__MODULE__{type: :belongs_to_many} = rel, ids, extra \\ %{}) do
    parent_id = Map.get(rel.parent_record.attributes, rel.local_key)
    conn = rel.related_module.__lyn_model_meta__().connection
    id_list = List.wrap(ids)

    Db.transaction(
      fn ->
        Enum.each(id_list, fn rid ->
          exists? =
            Db.table(rel.pivot_table, conn)
            |> Query.where(rel.foreign_pivot_key, parent_id)
            |> Query.where(rel.related_pivot_key, rid)
            |> Query.exists?()

          unless exists? do
            row =
              extra
              |> Map.new(fn {k, v} -> {to_string(k), v} end)
              |> Map.put(rel.foreign_pivot_key, parent_id)
              |> Map.put(rel.related_pivot_key, rid)

            Db.table(rel.pivot_table, conn) |> Query.insert(row)
          end
        end)
      end,
      connection: conn
    )

    :ok
  end

  def detach(%__MODULE__{type: :belongs_to_many} = rel, ids \\ nil) do
    parent_id = Map.get(rel.parent_record.attributes, rel.local_key)
    conn = rel.related_module.__lyn_model_meta__().connection

    q = Db.table(rel.pivot_table, conn) |> Query.where(rel.foreign_pivot_key, parent_id)
    q = if is_nil(ids), do: q, else: Query.where_in(q, rel.related_pivot_key, List.wrap(ids))
    Query.delete(q)
  end

  def sync(%__MODULE__{type: :belongs_to_many} = rel, ids) when is_list(ids) do
    conn = rel.related_module.__lyn_model_meta__().connection

    Db.transaction(
      fn ->
        detach(rel, nil)
        attach(rel, ids)
      end,
      connection: conn
    )

    :ok
  end
end

defmodule Lyn.Db.ModelQuery do
  @moduledoc "Model-scoped query wrapper supporting soft deletes, eager loading (`with`), and `find_or_fail!`."

  alias Lyn.Db
  alias Lyn.Db.{Query, Relation}
  alias Lyn.Runtime.RpcError

  defstruct model: nil, query: nil, eager: [], trashed: :without

  def new(model_mod) do
    meta = model_mod.__lyn_model_meta__()
    %__MODULE__{model: model_mod, query: Db.table(meta.table, meta.connection)}
  end

  def with_trashed(%__MODULE__{} = mq), do: %{mq | trashed: :with}
  def only_trashed(%__MODULE__{} = mq), do: %{mq | trashed: :only}

  def with(%__MODULE__{} = mq, relations) do
    rels = relations |> List.wrap() |> Enum.map(&to_string/1)
    %{mq | eager: Enum.uniq(mq.eager ++ rels)}
  end

  def select(%__MODULE__{} = mq, cols), do: %{mq | query: Query.select(mq.query, cols)}
  def distinct(%__MODULE__{} = mq), do: %{mq | query: Query.distinct(mq.query)}
  def where(%__MODULE__{} = mq, fun) when is_function(fun, 1), do: %{mq | query: Query.where(mq.query, fun)}
  def where(%__MODULE__{} = mq, col, val), do: %{mq | query: Query.where(mq.query, col, val)}
  def where(%__MODULE__{} = mq, col, op, val), do: %{mq | query: Query.where(mq.query, col, op, val)}
  def or_where(%__MODULE__{} = mq, col, val), do: %{mq | query: Query.or_where(mq.query, col, val)}
  def or_where(%__MODULE__{} = mq, col, op, val), do: %{mq | query: Query.or_where(mq.query, col, op, val)}
  def where_in(%__MODULE__{} = mq, col, vals), do: %{mq | query: Query.where_in(mq.query, col, vals)}
  def where_not_in(%__MODULE__{} = mq, col, vals), do: %{mq | query: Query.where_not_in(mq.query, col, vals)}
  def where_null(%__MODULE__{} = mq, col), do: %{mq | query: Query.where_null(mq.query, col)}
  def where_not_null(%__MODULE__{} = mq, col), do: %{mq | query: Query.where_not_null(mq.query, col)}
  def order_by(%__MODULE__{} = mq, col, dir \\ "ASC"), do: %{mq | query: Query.order_by(mq.query, col, dir)}
  def latest(%__MODULE__{} = mq, col \\ "created_at"), do: order_by(mq, col, "DESC")
  def oldest(%__MODULE__{} = mq, col \\ "created_at"), do: order_by(mq, col, "ASC")
  def limit(%__MODULE__{} = mq, n), do: %{mq | query: Query.limit(mq.query, n)}
  def offset(%__MODULE__{} = mq, n), do: %{mq | query: Query.offset(mq.query, n)}

  def get(%__MODULE__{} = mq) do
    rows = mq |> scoped_query() |> Query.get()
    models = Enum.map(rows, fn row -> mq.model.hydrate(row) end)
    apply_eager_loads(models, mq.model, mq.eager)
  end

  def first(%__MODULE__{} = mq), do: mq |> limit(1) |> get() |> List.first()

  def first_or_fail!(%__MODULE__{} = mq) do
    case first(mq) do
      nil ->
        short = mq.model |> Module.split() |> List.last()
        raise RpcError.new("#{short} not found", 404)

      record ->
        record
    end
  end

  def find(%__MODULE__{} = mq, id) do
    pk = mq.model.__lyn_model_meta__().primary_key
    mq |> where(pk, id) |> first()
  end

  def find_or_fail!(%__MODULE__{} = mq, id) do
    pk = mq.model.__lyn_model_meta__().primary_key
    mq |> where(pk, id) |> first_or_fail!()
  end

  def count(%__MODULE__{} = mq, col \\ "*"), do: mq |> scoped_query() |> Query.count(col)
  def exists?(%__MODULE__{} = mq), do: count(mq) > 0
  def value(%__MODULE__{} = mq, col), do: mq |> scoped_query() |> Query.value(col)
  def pluck(%__MODULE__{} = mq, col, key_col \\ nil), do: mq |> scoped_query() |> Query.pluck(col, key_col)

  def paginate(%__MODULE__{} = mq, per_page \\ 15, page \\ 1) do
    page_data = mq |> scoped_query() |> Query.paginate(per_page, page)
    models = Enum.map(page_data["items"], fn row -> mq.model.hydrate(row) end) |> apply_eager_loads(mq.model, mq.eager)
    Map.put(page_data, "items", models)
  end

  def update(%__MODULE__{} = mq, attrs), do: mq |> scoped_query() |> Query.update(attrs)

  def delete(%__MODULE__{} = mq) do
    meta = mq.model.__lyn_model_meta__()

    if meta.soft_deletes do
      now = DateTime.utc_now() |> Calendar.strftime("%Y-%m-%d %H:%M:%S")
      mq |> scoped_query() |> Query.update(%{meta.deleted_at_column => now})
    else
      mq |> scoped_query() |> Query.delete()
    end
  end

  # In the trash or not; after only_trashed only the rows in the trash
  def force_delete(%__MODULE__{trashed: :only} = mq), do: mq |> scoped_query() |> Query.delete()
  def force_delete(%__MODULE__{} = mq), do: Query.delete(mq.query)

  defp scoped_query(%__MODULE__{model: mod, query: q, trashed: trashed}) do
    meta = mod.__lyn_model_meta__()

    if meta.soft_deletes do
      case trashed do
        :without -> q |> together() |> Query.where_null(meta.deleted_at_column)
        :only -> q |> together() |> Query.where_not_null(meta.deleted_at_column)
        :with -> q
      end
    else
      q
    end
  end

  # The app's own conditions in brackets: "a OR b AND deleted_at IS NULL" also finds deleted rows with a
  defp together(%Query{has_or: true} = q), do: %{q | wheres: [{:nested, "AND", %{q | joins: [], orders: []}}]}
  defp together(q), do: q

  defp apply_eager_loads(models, _model_mod, []), do: models
  defp apply_eager_loads([], _model_mod, _eager), do: []

  defp apply_eager_loads(models, model_mod, eager) do
    grouped =
      Enum.reduce(eager, %{}, fn path, acc ->
        case String.split(path, ".", parts: 2) do
          [head] -> Map.update(acc, head, [], & &1)
          [head, tail] -> Map.update(acc, head, [tail], &(&1 ++ [tail]))
        end
      end)

    Enum.reduce(grouped, models, fn {rel_name, nested}, acc ->
      rel = model_mod.relation!(hd(acc), rel_name)
      Relation.eager_load(acc, rel, rel_name, nested)
    end)
  end
end

defmodule Lyn.Db.Model do
  @moduledoc """
  ActiveRecord ORM macro (`use Lyn.Db.Model`) with fail-closed mass assignment (`guarded: ["*"]`, H-21),
  type casts, hidden attributes, timestamps, soft deletes, dirty tracking, and safe relation dispatch.
  """

  alias Lyn.Db
  alias Lyn.Db.{ModelQuery, Query, Relation}

  defstruct module: nil,
            attributes: %{},
            original: %{},
            relations: %{},
            exists: false

  defmacro __using__(opts \\ []) do
    quote bind_quoted: [opts: opts] do
      @lyn_model_opts opts

      def __lyn_model_meta__ do
        short = __MODULE__ |> Module.split() |> List.last()
        default_table = Lyn.Db.Model.pluralize_snake(short)

        %{
          table: Keyword.get(@lyn_model_opts, :table, default_table),
          primary_key: Keyword.get(@lyn_model_opts, :primary_key, "id") |> to_string(),
          connection: Keyword.get(@lyn_model_opts, :connection, "default") |> to_string(),
          fillable: Keyword.get(@lyn_model_opts, :fillable, []) |> Enum.map(&to_string/1),
          guarded: Keyword.get(@lyn_model_opts, :guarded, ["*"]) |> Enum.map(&to_string/1),
          hidden: Keyword.get(@lyn_model_opts, :hidden, []) |> Enum.map(&to_string/1),
          casts: Keyword.get(@lyn_model_opts, :casts, %{}) |> Map.new(fn {k, v} -> {to_string(k), v} end),
          timestamps: Keyword.get(@lyn_model_opts, :timestamps, true),
          soft_deletes: Keyword.get(@lyn_model_opts, :soft_deletes, false),
          deleted_at_column: Keyword.get(@lyn_model_opts, :deleted_at_column, "deleted_at") |> to_string(),
          relations: Keyword.get(@lyn_model_opts, :relations, %{}) |> Map.new(fn {k, v} -> {to_string(k), v} end)
        }
      end

      def new(attrs \\ %{}), do: Lyn.Db.Model.new(__MODULE__, attrs)
      def hydrate(row), do: Lyn.Db.Model.hydrate(__MODULE__, row)
      def query, do: ModelQuery.new(__MODULE__)
      def where(col, val), do: query() |> ModelQuery.where(col, val)
      def where(col, op, val), do: query() |> ModelQuery.where(col, op, val)
      def with(rels), do: query() |> ModelQuery.with(rels)
      def with_trashed, do: query() |> ModelQuery.with_trashed()
      def only_trashed, do: query() |> ModelQuery.only_trashed()
      def all, do: query() |> ModelQuery.get()
      def find(id), do: query() |> ModelQuery.find(id)
      def find_or_fail!(id), do: query() |> ModelQuery.find_or_fail!(id)
      def create!(attrs), do: Lyn.Db.Model.create!(__MODULE__, attrs)
      def first_or_create!(match, extra \\ %{}), do: Lyn.Db.Model.first_or_create!(__MODULE__, match, extra)
      def update_or_create!(match, values), do: Lyn.Db.Model.update_or_create!(__MODULE__, match, values)
      def relation!(record, name), do: Lyn.Db.Model.build_relation!(__MODULE__, record, name)
    end
  end

  def new(mod, attrs \\ %{}) do
    rec = %__MODULE__{module: mod, attributes: %{}, original: %{}, relations: %{}, exists: false}
    if map_size(attrs) > 0, do: fill(rec, attrs), else: rec
  end

  def hydrate(mod, row) when is_map(row) do
    meta = mod.__lyn_model_meta__()

    casted =
      Map.new(row, fn {k, v} ->
        ks = to_string(k)
        {ks, cast_from_db(v, Map.get(meta.casts, ks))}
      end)

    %__MODULE__{module: mod, attributes: casted, original: casted, relations: %{}, exists: true}
  end

  def fillable?(mod, key) do
    meta = mod.__lyn_model_meta__()
    k = key |> to_string() |> String.trim()

    if not Regex.match?(~r/^[A-Za-z_][A-Za-z0-9_]*\z/, k) do
      false
    else
      if meta.fillable != [] do
        k in meta.fillable
      else
        norm_guarded = Enum.map(meta.guarded, &(String.trim(&1) |> String.downcase()))
        not ("*" in norm_guarded or String.downcase(k) in norm_guarded)
      end
    end
  end

  def totally_guarded?(mod) do
    meta = mod.__lyn_model_meta__()
    norm_guarded = Enum.map(meta.guarded, &(String.trim(&1) |> String.downcase()))
    meta.fillable == [] and "*" in norm_guarded
  end

  def fill(%__MODULE__{module: mod} = rec, attrs) when is_map(attrs) do
    if totally_guarded?(mod) and map_size(attrs) > 0 do
      raise RuntimeError,
            "Mass assignment is disabled on #{inspect(mod)}; declare :fillable or clear :guarded"
    end

    Enum.reduce(attrs, rec, fn {k, v}, acc ->
      ks = to_string(k)
      if fillable?(mod, ks), do: set_attribute(acc, ks, v), else: acc
    end)
  end

  def set_attribute(%__MODULE__{module: mod} = rec, key, val) do
    meta = mod.__lyn_model_meta__()
    ks = to_string(key)
    casted = cast_from_db(val, Map.get(meta.casts, ks))
    %{rec | attributes: Map.put(rec.attributes, ks, casted)}
  end

  def get_attribute(%__MODULE__{module: mod} = rec, key) do
    ks = to_string(key)

    cond do
      Map.has_key?(rec.attributes, ks) ->
        Map.get(rec.attributes, ks)

      Map.has_key?(rec.relations, ks) ->
        Map.get(rec.relations, ks)

      Map.has_key?(mod.__lyn_model_meta__().relations, ks) ->
        rel = build_relation!(mod, rec, ks)
        Relation.get_results(rel)

      true ->
        nil
    end
  end

  def get_key(%__MODULE__{module: mod} = rec) do
    Map.get(rec.attributes, mod.__lyn_model_meta__().primary_key)
  end

  def dirty(%__MODULE__{} = rec) do
    Enum.reduce(rec.attributes, %{}, fn {k, v}, acc ->
      if not Map.has_key?(rec.original, k) or Map.get(rec.original, k) !== v do
        Map.put(acc, k, v)
      else
        acc
      end
    end)
  end

  def dirty?(%__MODULE__{} = rec, attr \\ nil) do
    d = dirty(rec)
    if is_nil(attr), do: map_size(d) > 0, else: Map.has_key?(d, to_string(attr))
  end

  def save!(%__MODULE__{module: mod, exists: false} = rec) do
    meta = mod.__lyn_model_meta__()
    now = utc_now_str()

    attrs =
      if meta.timestamps do
        rec.attributes
        |> Map.put_new("created_at", now)
        |> Map.put_new("updated_at", now)
      else
        rec.attributes
      end

    db_row = encode_for_db(attrs, meta.casts)
    id_str = Db.table(meta.table, meta.connection) |> Query.insert_get_id(db_row)

    attrs =
      if Map.has_key?(attrs, meta.primary_key) and not is_nil(attrs[meta.primary_key]) do
        attrs
      else
        id_val =
          case Integer.parse(id_str) do
            {i, ""} -> i
            _ -> id_str
          end

        Map.put(attrs, meta.primary_key, id_val)
      end

    %{rec | attributes: attrs, original: attrs, exists: true}
  end

  def save!(%__MODULE__{module: mod, exists: true} = rec) do
    meta = mod.__lyn_model_meta__()
    changes = dirty(rec)

    if map_size(changes) == 0 do
      rec
    else
      now = utc_now_str()
      changes = if meta.timestamps, do: Map.put_new(changes, "updated_at", now), else: changes
      db_row = encode_for_db(changes, meta.casts)

      Db.table(meta.table, meta.connection)
      |> Query.where(meta.primary_key, get_key(rec))
      |> Query.update(db_row)

      merged = Map.merge(rec.attributes, changes)
      %{rec | attributes: merged, original: merged}
    end
  end

  def create!(mod, attrs) do
    mod.new(attrs) |> save!()
  end

  def update!(%__MODULE__{} = rec, attrs) do
    rec |> fill(attrs) |> save!()
  end

  def delete!(%__MODULE__{module: mod} = rec) do
    meta = mod.__lyn_model_meta__()

    if meta.soft_deletes do
      now = utc_now_str()
      rec |> set_attribute(meta.deleted_at_column, now) |> save!()
    else
      Db.table(meta.table, meta.connection)
      |> Query.where(meta.primary_key, get_key(rec))
      |> Query.delete()

      %{rec | exists: false}
    end
  end

  def force_delete!(%__MODULE__{module: mod} = rec) do
    meta = mod.__lyn_model_meta__()

    Db.table(meta.table, meta.connection)
    |> Query.where(meta.primary_key, get_key(rec))
    |> Query.delete()

    %{rec | exists: false}
  end

  def restore!(%__MODULE__{module: mod} = rec) do
    meta = mod.__lyn_model_meta__()
    rec |> set_attribute(meta.deleted_at_column, nil) |> save!()
  end

  def trashed?(%__MODULE__{module: mod} = rec) do
    meta = mod.__lyn_model_meta__()
    meta.soft_deletes and not is_nil(Map.get(rec.attributes, meta.deleted_at_column))
  end

  def first_or_create!(mod, match, extra \\ %{}) do
    q =
      Enum.reduce(match, mod.query(), fn {k, v}, acc ->
        ModelQuery.where(acc, to_string(k), v)
      end)

    case ModelQuery.first(q) do
      nil ->
        try do
          create!(mod, Map.merge(match, extra))
        rescue
          e in Db.Error ->
            if e.code == 19 or String.contains?(String.downcase(e.message), "unique") do
              ModelQuery.first(q) || reraise(e, __STACKTRACE__)
            else
              reraise e, __STACKTRACE__
            end
        end

      existing ->
        existing
    end
  end

  def update_or_create!(mod, match, values) do
    q =
      Enum.reduce(match, mod.query(), fn {k, v}, acc ->
        ModelQuery.where(acc, to_string(k), v)
      end)

    case ModelQuery.first(q) do
      nil -> create!(mod, Map.merge(match, values))
      existing -> update!(existing, values)
    end
  end

  def to_map(%__MODULE__{module: mod} = rec) do
    hidden = MapSet.new(mod.__lyn_model_meta__().hidden)

    base =
      rec.attributes
      |> Enum.reject(fn {k, _} -> MapSet.member?(hidden, k) end)
      |> Map.new()

    rels =
      rec.relations
      |> Enum.reject(fn {k, _} -> MapSet.member?(hidden, k) end)
      |> Map.new(fn {k, v} ->
        val =
          cond do
            is_list(v) -> Enum.map(v, &to_map/1)
            match?(%__MODULE__{}, v) -> to_map(v)
            true -> v
          end

        {k, val}
      end)

    Map.merge(base, rels)
  end

  def build_relation!(mod, rec, rel_name) do
    ks = to_string(rel_name)
    meta = mod.__lyn_model_meta__()

    case Map.get(meta.relations, ks) do
      nil ->
        raise ArgumentError, "Unknown relation '#{ks}' on #{inspect(mod)}"

      {:has_one, related, opts} ->
        fk = Keyword.get(opts, :foreign_key, singular_fk(mod)) |> to_string()
        lk = Keyword.get(opts, :local_key, meta.primary_key) |> to_string()
        %Relation{type: :has_one, parent_module: mod, parent_record: rec, related_module: related, foreign_key: fk, local_key: lk}

      {:has_many, related, opts} ->
        fk = Keyword.get(opts, :foreign_key, singular_fk(mod)) |> to_string()
        lk = Keyword.get(opts, :local_key, meta.primary_key) |> to_string()
        %Relation{type: :has_many, parent_module: mod, parent_record: rec, related_module: related, foreign_key: fk, local_key: lk}

      {:belongs_to, related, opts} ->
        rel_meta = related.__lyn_model_meta__()
        fk = Keyword.get(opts, :foreign_key, singular_fk(related)) |> to_string()
        ok = Keyword.get(opts, :owner_key, rel_meta.primary_key) |> to_string()
        %Relation{type: :belongs_to, parent_module: mod, parent_record: rec, related_module: related, foreign_key: fk, local_key: ok}

      {:belongs_to_many, related, pivot_table, opts} ->
        fpk = Keyword.get(opts, :foreign_pivot_key, singular_fk(mod)) |> to_string()
        rpk = Keyword.get(opts, :related_pivot_key, singular_fk(related)) |> to_string()

        %Relation{
          type: :belongs_to_many,
          parent_module: mod,
          parent_record: rec,
          related_module: related,
          local_key: meta.primary_key,
          pivot_table: to_string(pivot_table),
          foreign_pivot_key: fpk,
          related_pivot_key: rpk
        }
    end
  end

  defp singular_fk(mod) do
    short = mod |> Module.split() |> List.last()
    Macro.underscore(short) <> "_id"
  end

  def pluralize_snake(name) do
    snake = Macro.underscore(name)

    cond do
      Regex.match?(~r/[^aeiou]y\z/, snake) -> String.slice(snake, 0..-2//1) <> "ies"
      Regex.match?(~r/(?:s|x|ch|sh)\z/, snake) -> snake <> "es"
      true -> snake <> "s"
    end
  end

  defp cast_from_db(nil, _), do: nil
  defp cast_from_db(v, nil), do: v
  defp cast_from_db(v, t) when t in [:int, :integer, "int", "integer"] do
    cond do
      is_integer(v) -> v
      is_float(v) -> trunc(v)
      is_binary(v) -> case Integer.parse(String.trim(v)) do {i, _} -> i; :error -> 0 end
      true -> 0
    end
  end
  defp cast_from_db(v, t) when t in [:float, :double, :real, "float", "double", "real"] do
    cond do
      is_float(v) -> v
      is_integer(v) -> v * 1.0
      is_binary(v) -> case Float.parse(String.trim(v)) do {f, _} -> f; :error -> 0.0 end
      true -> 0.0
    end
  end
  defp cast_from_db(v, t) when t in [:bool, :boolean, "bool", "boolean"] do
    cond do
      is_boolean(v) -> v
      is_integer(v) -> v != 0
      is_binary(v) -> not (String.downcase(String.trim(v)) in ["", "0", "false", "off", "no"])
      true -> true
    end
  end
  defp cast_from_db(v, t) when t in [:string, "string"], do: to_string(v)
  defp cast_from_db(v, t) when t in [:array, :json, "array", "json"] do
    cond do
      is_list(v) or is_map(v) -> v
      is_binary(v) ->
        case JSON.decode(v) do
          {:ok, decoded} -> decoded
          _ -> []
        end
      true -> []
    end
  end
  defp cast_from_db(v, _), do: v

  defp encode_for_db(attrs, casts) do
    Map.new(attrs, fn {k, v} ->
      cast = Map.get(casts, k)

      encoded =
        cond do
          is_nil(v) -> nil
          cast in [:bool, :boolean, "bool", "boolean"] -> if(v, do: 1, else: 0)
          cast in [:array, :json, "array", "json"] and (is_list(v) or is_map(v)) -> JSON.encode!(v)
          true -> v
        end

      {k, encoded}
    end)
  end

  defp utc_now_str do
    DateTime.utc_now() |> Calendar.strftime("%Y-%m-%d %H:%M:%S")
  end
end
