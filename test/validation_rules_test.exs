defmodule Lyn.ValidationRulesTest do
  @moduledoc "What each rule accepts, and what it says when it doesn't."
  use ExUnit.Case, async: false

  alias Lyn.Db
  alias Lyn.Db.{Query, Schema, Table}
  alias Lyn.Validation.Validator

  # The messages for one value under a rule, [] when it is fine
  defp said(rule, value, data \\ %{}) do
    {_, errors} = Validator.check(Map.put(data, "f", value), %{"f" => rule})
    Map.get(errors, "f", [])
  end

  test "sizes count characters, items or the number itself" do
    for {rule, value, message} <- [
          {"min:3", "abc", nil},
          {"min:3", "äb", "The f field must be at least 3 characters."},
          {"max:3", "äbc", nil},
          {"max:3", "abcd", "The f field may not be greater than 3 characters."},
          {"between:2,3", "abcd", "The f field must be between 2 and 3 characters."},
          {"between:2,3", "abc", nil},
          {"size:3", "ab", "The f must be 3 characters."},
          {"size:3", "abc", nil},
          {"numeric|min:3", "2.5", "The f field must be at least 3."},
          {"numeric|min:2.5", 2.5, nil},
          {"numeric|max:3", "3.5", "The f field may not be greater than 3."},
          {"numeric|max:3.5", 4, "The f field may not be greater than 3.5."},
          {"numeric|between:1,2.5", "9", "The f field must be between 1 and 2.5."},
          {"numeric|size:3", "4", "The f must be 3."},
          {"int|size:3", 3, nil},
          {"array|min:2", [1], "The f field must have at least 2 items."},
          {"array|max:1", [1, 2], "The f field may not have more than 1 items."},
          {"array|between:2,3", [1], "The f field must have between 2 and 3 items."},
          {"array|between:1,3", [1], nil},
          {"array|size:1", %{"a" => 1}, nil},
          {"array|size:2", %{"a" => 1}, "The f must contain 2 items."},
          # A list where one value belongs
          {"min:1", [1], "The f field must be a single value of at least 1."},
          {"max:1", [1], "The f field must be a single value of at most 1."},
          {"between:1,2", [1], "The f field must be between 1 and 2."}
        ] do
      assert {rule, value, List.wrap(message)} == {rule, value, said(rule, value)}
    end

    # Text where a number belongs is told once, not measured as well
    for rule <- ["min:3", "max:3", "between:1,2", "size:3"], do: assert(said("numeric|" <> rule, "abc") == ["The f field must be a number."])
    assert_raise ArgumentError, ~r/two comma-separated/, fn -> said("between:1", "a") end
    assert_raise ArgumentError, ~r/numeric parameter/, fn -> said("size:big", "a") end
    assert said("min", "a") == []
  end

  test "formats" do
    good = %{
      "email" => ["a@b.co", "a.b+c@x-y.example"], "url" => ["https://a.example/x", "http://localhost"], "uuid" => ["550e8400-e29b-41d4-a716-446655440000"],
      "ip" => ["127.0.0.1", "::1"], "slug" => ["a", "a-b-1"], "alpha" => ["žluť"], "alpha_num" => ["ž1"], "alpha_dash" => ["a_b-1"], "json" => ["[1]", "null"],
      "accepted" => [true, 1, "1", "yes", " ON ", "true"], "bool" => [true, 0, "1", "false"], "date" => ["2026-02-28", "2026-02-28T10:00:00", "2026-02-28T10:00:00Z", "2026-02-28 10:00:59"],
      "in:a, b,1" => ["a", "b", 1, true], "not_in:a,b" => ["c", 2], "array" => [[1], %{"a" => 1}]
    }

    bad = %{
      "email" => ["a", "a@b", "a@b.co x", 7], "url" => ["ftp://a.example", "example.com", "https://", 7], "uuid" => ["550e8400e29b41d4a716446655440000", 7],
      "ip" => ["256.0.0.1", "x"], "slug" => ["A", "a--b", "-a", 7], "alpha" => ["a1", 7], "alpha_num" => ["a b"], "alpha_dash" => ["a b", "ž", 7], "json" => ["{", 7],
      "accepted" => ["no", 0, false], "bool" => ["maybe", 2], "date" => ["2026-02-30", "28.02.2026", "2026-02-30 10:00", 7],
      "in:a,b" => ["c", ["a"], false], "not_in:a,b" => ["a", ["c"]], "array" => ["a"]
    }

    for {rule, values} <- good, value <- values, do: assert({rule, value, []} == {rule, value, said(rule, value)})
    for {rule, values} <- bad, value <- values, do: assert({rule, value, 1} == {rule, value, length(said(rule, value))})
  end

  test "a regex keeps its own bars, brackets and flags" do
    assert said("regex:/^(a|b)$/i|max:1", "A") == []
    assert said("regex:/^(a|b)$/|max:1", "c") == ["The f field format is invalid."]
    assert said("regex:{^(a{1,2}|b)$}|max:1", "aa") == ["The f field may not be greater than 1 characters."]
    for rule <- ["regex:(^(x|y)$)", "regex:[^x|y$]", "regex:<^x|y$>", ~S"regex:/^x\/?|y$/", "regex:  #^x|y$#"], do: assert({rule, []} == {rule, said(rule, "x")})
    # Without delimiters it ends at the bar, as every rule
    assert said("regex:^x$|max:3", "x") == []
    assert said("regex:/(/", "x") == ["The f field format is invalid."]
    assert said("regex:/x", "/x") == []
    assert said("regex:/x/", 7) == ["The f field format is invalid."]
  end

  test "two fields that belong together" do
    assert said("same:g", "a", %{"g" => "a"}) == []
    assert said("same:g", "a", %{"g" => "b"}) == ["The f and g must match."]
    assert said("different:g", "a", %{"g" => "a"}) == ["The f and g must be different."]
    assert said("different:deep.g", "a", %{"deep" => %{"g" => "b"}}) == []
    assert said("confirmed", "a") == ["The f confirmation does not match."]
    assert said("confirmed", "a", %{"f_confirmation" => "a"}) == []
  end

  test "rules that are functions" do
    even = fn value -> if rem(value, 2) == 0, do: :ok, else: "#{value} is odd" end
    assert said([even], 2) == []
    assert said([even], 3) == ["3 is odd"]
    assert said(["int", fn "f", value -> value > 1 end], 1) == ["The f field is invalid."]
    assert said([fn _, value, data -> if value != data["g"], do: {:error, :not_g} end], 1, %{"g" => 2}) == ["not_g"]
    assert said([fn _ -> nil end, fn _ -> :something end], 1) == []
    {_, errors} = Validator.check(%{f: 1}, %{f: [fn _ -> false end]}, %{f: "Not that one"})
    assert errors == %{"f" => ["Not that one"]}
  end

  test "lists of things, by * and by number" do
    rules = %{"items" => "required|array", "items.*.name" => "required|max:3", "items.*.tags.*" => "alpha"}
    data = %{"items" => [%{"name" => "pen", "tags" => ["a"], "more" => 1}, %{"name" => "pencil", "tags" => ["1"]}, %{}]}
    assert {_, errors} = Validator.check(data, rules)
    assert errors == %{"items.1.name" => ["The items.1.name field may not be greater than 3 characters."], "items.1.tags.0" => ["The items.1.tags.0 field may only contain letters."], "items.2.name" => ["The items.2.name field is required."]}

    # Only what was checked comes back, each at its place
    assert {%{"items" => [%{"name" => "a"}, %{}]}, %{}} = Validator.check(%{"items" => [%{"name" => "a", "price" => 0}, %{"price" => 1}]}, %{"items.*.name" => "max:3"})
    assert {%{"by" => %{"x" => %{"n" => 1}, "y" => %{"n" => 2}}}, %{}} = Validator.check(%{"by" => %{"x" => %{"n" => 1}, "y" => %{"n" => 2, "m" => 3}}}, %{"by.*.n" => "int"})
    assert {%{"rows" => [nil, "b"]}, errors} = Validator.check(%{"rows" => ["a", "b"]}, %{"rows.1" => "required", "rows.7" => "required", "rows.x" => "required", "rows.1.deep" => "required"})
    assert Enum.sort(Map.keys(errors)) == ["rows.1.deep", "rows.7", "rows.x"]

    # What isn't a list, or isn't there
    for {data, field, message} <- [
          {%{}, "items", "The items field is required."},
          {%{"items" => "x"}, "items", "The items field must be an array."},
          {%{"items" => []}, "items", "The items field is required."},
          {%{"items" => [%{}]}, "items.0.tags", "The items.0.tags field is required."}
        ] do
      assert {_, %{^field => [^message]}} = Validator.check(data, %{"items.*.tags.*" => "required"})
    end

    assert {_, %{"items" => ["Give some"]}} = Validator.check(%{}, %{"items.*.a" => "required", "items.*.b" => "required"}, %{"items.*.a.required" => "Give some", "items.required" => "Give some"})
    assert {%{}, %{}} = Validator.check(%{}, %{"items.*.a" => "sometimes|required"})
  end

  test "missing values, and messages of one's own" do
    assert {%{"a" => nil}, %{}} = Validator.check(%{"a" => nil}, %{"a" => "nullable|int"})
    assert {%{}, %{}} = Validator.check(%{}, %{"a" => "sometimes|required|int", "b" => "int"})
    assert {%{"a" => ""}, %{"a" => ["The a field is required."]}} = Validator.check(%{"a" => ""}, %{"a" => "sometimes|required"})
    messages = %{"a.min" => "Longer", "b" => "Not b"}
    assert {_, %{"a" => ["Longer"], "b" => ["Not b"]}} = Validator.check(%{"a" => "x", "b" => "x"}, %{"a" => "min:2", "b" => "int"}, messages)
  end

  test "unique, but for the row itself, and exists" do
    Db.reset()
    on_exit(&Db.reset/0)
    Db.connect("sqlite::memory:")
    Schema.create("codes", fn t -> t |> Table.id() |> Table.string("f") |> Table.string("other") end)
    Db.table("codes") |> Query.insert(%{"f" => "taken", "other" => "here"})

    assert said("unique:codes", "taken") == ["The f has already been taken."]
    assert said("unique:codes", "free") == []
    assert said("unique:codes,f,1", "taken") == []
    assert said("unique:codes,f,2", "taken") == ["The f has already been taken."]
    assert said("unique:codes,f,here,other", "taken") == []
    assert said("exists:codes,other", "here") == []
    assert said("exists:codes", "here") == ["The selected f is invalid."]
  end
end
