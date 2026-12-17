defmodule Lyn.ValidatedDataTest do
  @moduledoc "What validate! gives back has the shape of what it was given."
  use ExUnit.Case, async: true

  alias Lyn.Validation.{ValidationError, Validator}

  test "a list checked item by item stays a list, with only the checked keys" do
    data = %{"items" => [%{"sku" => "a", "qty" => 2, "admin" => true}, %{"sku" => "b", "qty" => 1}], "other" => 1}
    rules = %{"items.*.sku" => "required|string", "items.*.qty" => "integer"}
    assert Validator.validate!(data, rules) == %{"items" => [%{"sku" => "a", "qty" => 2}, %{"sku" => "b", "qty" => 1}]}
    # A rule for the list itself gives all of it, as a rule for any other value does
    assert Validator.validate!(data, Map.put(rules, "items", "required|array")) == Map.take(data, ["items"])
  end

  test "lists of plain values and lists in lists" do
    assert Validator.validate!(%{"tags" => ["a", "b"]}, %{"tags.*" => "string"}) == %{"tags" => ["a", "b"]}
    data = %{"rows" => [%{"cells" => [%{"v" => 1, "x" => 0}, %{"v" => 2}]}, %{"cells" => [%{"v" => 3}]}]}
    assert Validator.validate!(data, %{"rows.*.cells.*.v" => "integer"}) == %{"rows" => [%{"cells" => [%{"v" => 1}, %{"v" => 2}]}, %{"cells" => [%{"v" => 3}]}]}
  end

  test "items keep their place when one has nothing to check" do
    data = %{"items" => [%{"note" => "x"}, %{"sku" => "b"}]}
    assert Validator.validate!(data, %{"items.*.sku" => "string"}) == %{"items" => [%{}, %{"sku" => "b"}]}
  end

  test "more than ten items stay in order" do
    items = for i <- 1..12, do: %{"n" => i}
    assert Validator.validate!(%{"items" => items}, %{"items.*.n" => "integer"}) == %{"items" => items}
  end

  test "a map checked key by key, also one with numbers for keys, stays a map" do
    data = %{"prices" => %{"0" => 1, "1" => 2}, "labels" => %{"de" => "Tee"}}
    assert Validator.validate!(data, %{"prices.*" => "integer", "labels.*" => "string"}) == data
  end

  test "an empty list and an index of its own" do
    assert Validator.validate!(%{"items" => []}, %{"items" => "array", "items.*.sku" => "string"}) == %{"items" => []}
    assert Validator.validate!(%{"items" => [%{"a" => 1}, %{"a" => 2}]}, %{"items.1.a" => "integer"}) == %{"items" => [%{}, %{"a" => 2}]}
  end

  test "errors still name the place" do
    e = assert_raise ValidationError, fn -> Validator.validate!(%{"items" => [%{"sku" => "a"}, %{"sku" => ""}]}, %{"items.*.sku" => "required"}) end
    assert Map.keys(e.errors) == ["items.1.sku"]
  end
end
