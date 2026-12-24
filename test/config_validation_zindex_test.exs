defmodule Lyn.ConfigValidationZIndexTest do
  use ExUnit.Case, async: false

  alias Lyn.Config.{Config, Env}
  alias Lyn.Db
  alias Lyn.Db.{Query, Schema, Table}
  alias Lyn.Ui.ZIndex
  alias Lyn.Validation.{ValidationError, Validator}

  setup do
    Env.reset()
    Config.reset()
    ZIndex.reset()
    Db.disconnect()

    on_exit(fn ->
      Env.reset()
      Config.reset()
      ZIndex.reset()
      Db.disconnect()
    end)

    :ok
  end

  describe "Env" do
    test "parses .env with quotes, escapes, multiline, interpolation, and defaults" do
      tmp = Path.join(System.tmp_dir!(), "lyn_env_test_#{System.unique_integer([:positive])}.env")

      File.write!(tmp, """
      # comment
      export APP_NAME="Lyn Elixir"
      DB_HOST=127.0.0.1
      DB_PORT=5432
      DB_URL="postgres://${DB_HOST}:${DB_PORT}/${DB_NAME:-myapp}"
      ESC="line1\\nline2\\t\\"ok\\""
      SINGLE='raw\\n${DB_HOST}'
      MULTI="hello
      world"
      FLAG_TRUE=true
      FLAG_FALSE=false
      COUNT=42
      API_SECRET=super-secret-value-1234567890
      """)

      on_exit(fn -> File.rm(tmp) end)

      Env.load(tmp)
      assert Env.get("APP_NAME") == "Lyn Elixir"
      assert Env.get("DB_URL") == "postgres://127.0.0.1:5432/myapp"
      assert Env.get("ESC") == "line1\nline2\t\"ok\""
      assert Env.get("SINGLE") == "raw\\n${DB_HOST}"
      assert Env.get("MULTI") == "hello\nworld"
      assert Env.get("FLAG_TRUE") === true
      assert Env.get("FLAG_FALSE") === false
      assert Env.get("COUNT") == "42"
      assert Env.require!("APP_NAME") == "Lyn Elixir"

      assert_raise RuntimeError, ~r/Required environment variable/, fn ->
        Env.require!("DOES_NOT_EXIST_KEY")
      end

      masked = Env.masked()
      assert masked["APP_NAME"] == "Lyn Elixir"
      assert masked["API_SECRET"] == "••••••••"

      # Studio's view hides only the middle of a secret, and keeps whole values out of short ones
      assert Env.mask_middle("sk_live_0123456789abcdef3f9a") == "sk_l••••••••3f9a"
      assert Env.mask_middle("abcdefxyzyz") == "ab••••••••yz"
      assert Env.mask_middle("short") == "••••••••"
      assert Env.mask_middle("ééabcdefüü") == "éé••••••••üü"
      rows = Map.new(Env.partly_masked(), &{&1["key"], &1})
      assert rows["API_SECRET"]["masked"] == true
      refute rows["API_SECRET"]["value"] == Env.loaded("API_SECRET")
      assert rows["APP_NAME"] == %{"key" => "APP_NAME", "value" => "Lyn Elixir", "masked" => false}
      assert Env.loaded("API_SECRET") == Env.get("API_SECRET")
      System.put_env("LYN_TEST_PROCESS_ONLY", "from-process")
      assert Env.loaded("LYN_TEST_PROCESS_ONLY") == nil
      System.delete_env("LYN_TEST_PROCESS_ONLY")
    end

    test "H-02: a name that isn't known is production, and the log says so once" do
      is = fn name ->
        Env.set("APP_ENV", name)
        Env.is_production?()
      end

      for name <- ["development", "dev", "local", "test", "testing", " Local ", "DEV", " "] do
        refute is.(name)
        assert Env.unknown_stage() == nil
      end

      for name <- ["production", "prod", "PROD "] do
        assert is.(name)
        assert Env.unknown_stage() == nil
      end

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          for name <- ["staging", "prodution", "x\n[lyn] y\e"], _ <- 1..2 do
            assert is.(name)
            assert Env.unknown_stage() =~ ~r/\AAPP_ENV=[\x20-\x7e]+ counts as production\. Where you develop, write local/
          end
        end)

      assert length(String.split(log, "counts as production")) == 4
      Env.set("APP_ENV", "prodution")
      assert_raise RuntimeError, ~r/APP_ENV=prodution counts as production/, fn -> Lyn.Http.App.refuse_in_production!("App.studio") end
    end

    test "H-02: detects production mode and rejects weak or placeholder secrets" do
      Env.set("LYN_ENV", "production")
      assert Env.is_production?()
      assert_raise RuntimeError, ~r/at least 32/, fn -> Env.check_secret!("short", "LYN_SECRET") end
      assert_raise RuntimeError, ~r/placeholder/, fn -> Env.check_secret!("changeme-123456789012345678901234567890", "LYN_SECRET") end
      assert Env.check_secret!(String.duplicate("a", 32), "LYN_SECRET") == String.duplicate("a", 32)
    end
  end

  describe "Config" do
    test "supports dot-notation merge, get, set, has?, and reset" do
      Config.merge(%{"app" => %{"name" => "Kanban", "debug" => true}, "db" => %{"port" => 5432}})
      assert Config.get("app.name") == "Kanban"
      assert Config.get("db.port") == 5432
      assert Config.get("missing.key", :fallback) == :fallback
      assert Config.has?("app.debug")
      refute Config.has?("app.nope")

      Config.set("app.nested.deep", 99)
      assert Config.get("app.nested.deep") == 99
    end
  end

  describe "Validator" do
    test "validates all core rules including numeric vs string sizing, regex |, and unknown rules" do
      data = %{
        "name" => "Ada",
        "email" => "ada@example.com",
        "age" => 28,
        "score" => "9.5",
        "active" => true,
        "role" => "admin",
        "banned" => "guest",
        "site" => "https://example.com",
        "tags" => ["a", "b"],
        "code" => "AB-12",
        "password" => "secret123",
        "password_confirmation" => "secret123",
        "agree" => "yes",
        "dob" => "2000-01-15",
        "uid" => "550e8400-e29b-41d4-a716-446655440000",
        "ip" => "127.0.0.1",
        "payload" => "{\"a\":1}",
        "slug" => "hello_world-1",
        "word" => "Alpha",
        "alnum" => "Alpha123",
        "other" => "diff"
      }

      rules = %{
        "name" => "required|string|min:2|max:10",
        "email" => "required|email",
        "age" => "required|integer|between:18,65",
        "score" => "numeric|min:5|max:10",
        "active" => "boolean",
        "role" => "in:admin,editor",
        "banned" => "not_in:root,super",
        "site" => "url",
        "tags" => "array|size:2",
        "code" => ["regex:/^(AB|CD)-\\d{2}$/"],
        "password" => "confirmed",
        "agree" => "accepted",
        "dob" => "date",
        "uid" => "uuid",
        "ip" => "ip",
        "payload" => "json",
        "slug" => "alpha_dash",
        "word" => "alpha",
        "alnum" => "alpha_num",
        "other" => "different:name"
      }

      {validated, errors} = Validator.check(data, rules)
      assert errors == %{}
      assert validated["email"] == "ada@example.com"
      assert Validator.validate!(data, rules)["name"] == "Ada"
    end

    test "a number or a date has no line break at its end, as the other rules have none" do
      ok? = fn rule, value ->
        try do
          Validator.validate!(%{"a" => value}, %{"a" => rule}) == %{"a" => value}
        rescue
          e in ValidationError -> not is_map_key(e.errors, "a")
        end
      end

      for {rule, value} <- [{"numeric", "12"}, {"numeric", " 1.5 "}, {"date", "2026-12-23"}, {"date", " 2026-12-23 10:00"}, {"integer", "12"}, {"alpha", "ab"}] do
        assert {rule, value, true} == {rule, value, ok?.(rule, value)}
        for bad <- [value <> "\n", value <> "\r\n", "\n" <> value], do: assert({rule, bad, false} == {rule, bad, ok?.(rule, bad)})
      end
    end

    test "fails closed on unknown rule and returns structured ValidationError" do
      assert_raise ArgumentError, ~r/Unknown validation rule/, fn ->
        Validator.check(%{"x" => "1"}, %{"x" => "made_up_rule"})
      end

      {_vals, errs} = Validator.check(%{"email" => "not-an-email", "age" => "abc"}, %{"email" => "required|email", "age" => "integer"})
      assert Map.has_key?(errs, "email")
      assert_raise ValidationError, fn -> Validator.validate!(%{"email" => "bad"}, %{"email" => "email"}) end
    end

    test "validates unique and exists rules against SQLite DB" do
      Db.connect("sqlite::memory:")

      Schema.create("users", fn t ->
        t |> Table.id() |> Table.string("email")
      end)

      Db.table("users") |> Query.insert(%{"email" => "taken@example.com"})

      assert {_, %{"email" => _}} = Validator.check(%{"email" => "taken@example.com"}, %{"email" => "unique:users,email"})
      assert {_, errs1} = Validator.check(%{"email" => "new@example.com"}, %{"email" => "unique:users,email"})
      assert errs1 == %{}
      assert {_, errs2} = Validator.check(%{"email" => "taken@example.com"}, %{"email" => "exists:users,email"})
      assert errs2 == %{}
      assert {_, %{"email" => _}} = Validator.check(%{"email" => "nobody@example.com"}, %{"email" => "exists:users,email"})
    end
  end

  describe "ZIndex" do
    test "exposes standard layers, stacking order, next() increments, and css_vars" do
      assert ZIndex.layer("base") == 0
      assert ZIndex.layer("sticky") == 100
      assert ZIndex.layer("dropdown") == 200
      assert ZIndex.layer("overlay") == 300
      assert ZIndex.layer("drawer") == 400
      assert ZIndex.layer("modal") == 500
      assert ZIndex.layer("popover") == 600
      assert ZIndex.layer("toast") == 700
      assert ZIndex.layer("tooltip") == 800

      assert ZIndex.next("modal") == 501
      assert ZIndex.next("modal") == 502
      assert ZIndex.next("modal") == 503
      assert String.contains?(ZIndex.css_vars(), "--z-modal:500;")
    end
  end
end
