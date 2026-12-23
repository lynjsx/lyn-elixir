defmodule Lyn.MaskTest do
  @moduledoc """
  The one function that takes passwords out of the messages that Studio and the Admin Console show: addresses with and
  without a scheme, `password=`, the app's own secrets, and texts of any size and origin.
  """
  use ExUnit.Case, async: false

  alias Lyn.Config.Env
  alias Lyn.Dev.{Mask, Redact}
  alias Lyn.Live
  alias Lyn.Mail.Mailer
  alias Lyn.Test.DevApp

  @m "••••••••"

  defp same(cases), do: for({text, want} <- cases, do: assert({text, want} == {text, Mask.secrets(text)}))

  setup do
    DevApp.reset()
    on_exit(&DevApp.reset/0)
  end

  test "the user and password of an address" do
    same([
        {"can't reach redis://app:S3cr/et@1@cache.example:6379/0 now", "can't reach redis://#{@m}@cache.example:6379/0 now"},
        {"app:S3cr/et@1@host", "#{@m}@host"},
        {"dial (app:S3cr/et@1@host:6379): refused", "dial (#{@m}@host:6379): refused"},
        {"\"app:S3cr/et@1@host\"", "\"#{@m}@host\""},
        {"url=app:S3cr/et@1@host", "url=#{@m}@host"},
        {"redis://:onlypassword@host/1", "redis://#{@m}@host/1"},
        {"a:one@h1 b:two@h2", "#{@m}@h1 #{@m}@h2"},
        {"a:one@h1,redis://b:two@h2", "#{@m}@h2"},
        {"postgres://u:p%40x@[::1]:5432/db", "postgres://#{@m}@[::1]:5432/db"},
        {"{\"id\":7,\"url\":\"app:S3cr/et@1@h\"}", "{\"id\":7,\"url\":\"#{@m}@h\"}"},
        {"\"app\":7x@h", "\"app\"#{@m}@h"},
        {"{\"url\":\"redis://a:b@h\",\"n\":1}", "{\"url\":\"redis://#{@m}@h\",\"n\":1}"}
    ])

    # Nobody's password: an address of a person, JSON, a function's name, a time
    for text <- [
        "ann@x.example", "{\"to\":\"ann@x.example\"}", "{\"id\":7,\"to\":\"ann@x.example\"}", "[{\"n\":-1.5e3,\"ok\":true,\"no\":null},\"ann@x.example\"]",
        "{\"a\":{\"to\":[\"ann@x.example\",\"bo@x.example\"]}}", "error: ann@x.example isn't there",
        "lyn_db:query/2 failed", "at 10:30", "https://x.example/a:b", "a::b@c", "a:", "@", ""],
        do: assert(text == Mask.secrets(text))
  end

  test "settings" do
    same([
        {"host=db password=S3cr3t user=app", "host=db password=#{@m} user=app"},
        {"PWD=abc;Server=x", "PWD=#{@m};Server=x"},
        {"passwd = 'two words' next", "passwd = #{@m} next"},
        {~s(%{"password" => "two words", x: 1}), ~s(%{"password" => #{@m}, x: 1})},
        {~s([user: "app", password: "two words"]), ~s([user: "app", password: #{@m}])},
        {"{\"password\": \"abc\", \"n\": 1}", "{\"password\": #{@m}, \"n\": 1}"},
        {"no password here", "no password here"}
    ])
  end

  test "the app's own secrets, wherever they are said: those of .env by their names, and those its code gave to Lyn" do
    dir = DevApp.folder(%{
      ".env" => "PAY_KEY=pay-key-1234\nPLAIN=plain-value\nOLDPWD=/some/folder\nPIN_TOKEN=abc\nSERVICE_KEY=/etc/hosts\nDB_PASSWORD=/not/a/file\n",
      "ui/.gitkeep" => ""
    })

    before = System.get_env("OLDPWD")
    System.delete_env("OLDPWD")
    on_exit(fn -> for name <- ~w(PAY_KEY PLAIN PIN_TOKEN SERVICE_KEY DB_PASSWORD), do: System.delete_env(name) end)
    on_exit(fn -> if before, do: System.put_env("OLDPWD", before), else: System.delete_env("OLDPWD") end)
    Env.load(Path.join(dir, ".env"))
    assert Mask.message("401 for pay-key-1234, not plain-value or abc in /some/folder or /etc/hosts, /not/a/file") ==
             "401 for #{@m}, not plain-value or abc in /some/folder or /etc/hosts, #{@m}"

    Mailer.use_smtp(host: "h", username: "u", password: "mail pass phrase")
    Live.use_hub("https://hub.example", "hub secret")
    assert Mask.message("mail pass phrase, hub secret") == "#{@m}, #{@m}"
    Live.use_mercure("https://hub.example", "mercure key")
    Mailer.use_resend("resend-key")
    assert Mask.message("mercure key, resend-key, mail pass phrase") == "#{@m}, #{@m}, mail pass phrase"
  end

  test "the arguments of the call that failed stay out of the log" do
    stack =
      try do
        String.to_integer(Process.get(:nothing, "S3cret"))
      rescue
        _ -> __STACKTRACE__
      end

    assert [{:erlang, :binary_to_integer, ["S3cret"], _} | _] = stack
    assert [{:erlang, :binary_to_integer, 1, _}, {__MODULE__, _, 1, _} | _] = Mask.stack(stack)
    assert [{fun, 2, []}] = Mask.stack([{&Kernel.+/2, [1, "S3cret"], []}])
    assert is_function(fun)
  end

  test "only addresses, in what isn't a message: there a colon and an @ say nothing" do
    for {text, want} <- [
        {"<a href=\"redis://u:S3cr/et@1@h/0\">", "<a href=\"redis://#{@m}@h/0\">"},
        {"mailto:ann@x.example", "mailto:ann@x.example"},
        {"https://x.example/@ann", "https://x.example/@ann"},
        {"see https://x.example and ann@x.example", "see https://x.example and ann@x.example"},
        {"@ann://x", "@ann://x"}, {"", ""}],
        do: assert({text, want} == {text, Mask.urls(text)})
  end

  test "the secrets in an address's query, and in that of an address in it, however it is encoded" do
    assert Redact.queries("/a?page=1#token=x") == "/a?page=1#token=x"
    assert Redact.queries("/a?api_key=1&x=1&reset%5Ftoken=2") == "/a?api_key=#{@m}&x=1&reset%5Ftoken=#{@m}"
    assert Redact.queries("/a?token=&b") == "/a?token=&b"

    for next <- ["/x?token=abc", "%2Fx%3Ftoken%3Dabc", "%252Fx%253Fa%253D1%2526token%253Dabc", "/x?a=1%26token=abc", "%2525252525252Fx"] do
      for mask <- [&Redact.queries/1, &Mask.secrets/1, &Redact.text(&1, []), &Redact.value(&1, [])] do
        assert {next, mask.("/login?next=#{next}&b=2")} == {next, "/login?next=#{@m}&b=2"}
      end
    end

    for next <- ["/x?page=2", "%2Fx%3Fpage%3D2", "100%25", "a%", "%2Ftoken%3Dabc", "/x?token=", "%ff%3D"] do
      assert Redact.queries("/login?next=#{next}&b=2") == "/login?next=#{next}&b=2"
      assert Mask.message("no page at /login?next=#{next}&b=2") == "no page at /login?next=#{next}&b=2"
    end

    # A field of a form, a header, a message
    assert Redact.value(%{"next" => "/reset?token=abc", "back" => "%2Freset%3Ftoken%3Dabc", "page" => "a%3Db"}) == %{"next" => "/reset?token=#{@m}", "back" => @m, "page" => "a%3Db"}
    assert Redact.headers(%{"Referer" => "http://x.example/login?next=%2Freset%3Ftoken%3Dabc"}, []) == %{"Referer" => "http://x.example/login?next=#{@m}"}
    assert Mask.reason(%RuntimeError{message: "GET /reset?token=abc: 404, from \"/in?next=%2Freset%3Ftoken%3Dabc\""}) == "GET /reset?token=#{@m} 404, from \"/in?next=#{@m}\""
  end

  test "two addresses with passwords in one word" do
    assert Mask.message("tried a:pw1@one,redis://c:pw2@two") == "tried #{@m}@two"
    assert Mask.message("hosts=redis://c:pw1@one,d:pw2@two!") == "hosts=redis://#{@m}@two!"
  end

  test "why something failed" do
    assert Mask.reason("no such table") == "no such table"
    assert Mask.reason("") == ~s("")
    assert Mask.reason(%RuntimeError{message: "app:S3cr/et@1@host"}) == "#{@m}@host"
    assert Mask.reason(:error, %RuntimeError{message: "locked"}) == "locked"
    assert Mask.reason(:exit, :killed) == "** (exit) :killed"
    assert Mask.reason(:throw, "app:S3cr/et@1@host") == "** (throw) #{@m}@host"
    # The arguments of a call that failed, also of one within another
    assert Mask.reason(:exit, {:noproc, {GenServer, :call, [:db, {:sign_in, "S3cret"}, 5000]}}) == "** (exit) {:noproc, {GenServer, :call, 3}}"
    assert Mask.reason(:exit, {{:noproc, {:gen, :call, ["S3cret"]}}, {GenServer, :call, ["S3cret"]}}) == "** (exit) {{:noproc, {:gen, :call, 1}}, {GenServer, :call, 1}}"
    refute Mask.reason(:exit, {:badarith, [{:erlang, :+, ["S3cret", 1], []}]}) =~ "S3cret"
    assert Mask.reason(:exit, {:shutdown, [1, 2]}) == "** (exit) {:shutdown, [1, 2]}"
    text = Mask.reason({:failed, %{url: "redis://a:S3cr/et@1@h"}})
    assert text =~ "#{@m}@h" and not (text =~ "S3cr")
    # A term of many megabytes isn't written out whole
    assert byte_size(Mask.reason({:failed, Enum.to_list(1..500_000)})) < 5000
  end

  test "any bytes, any length: valid text comes out, soon, and at most 1,000 characters" do
    assert Mask.message(String.duplicate("é", 1500)) == String.duplicate("é", 1000) <> "…"
    assert Mask.message(["a", "bc"]) == "abc"
    assert Mask.start("abc", 2) == {"ab…", true}
    assert Mask.start("abc", 3) == {"abc", false}
    assert Mask.cut("aé日🍵z", 4) == "aé日🍵…"
    assert Mask.cut("aé日🍵", 4) == "aé日🍵"
    odd = Mask.message(<<255, 254, "redis://a:b", 200, "@h">>)
    assert String.valid?(odd) and not (odd =~ "a:b")
    # The password stands where the message is cut
    refute Mask.message(String.duplicate("x", 990) <> " redis://app:S3cr/et@1@host") =~ "S3"

    for part <- ["a:", "@", "a:b@", "password=", "://", "%3d", "?a=%3d", "&", "%25", "\"x\":\"", " ", <<255>>] do
      {micro, _} = :timer.tc(fn -> Mask.message(String.duplicate(part, div(8_000_000, byte_size(part)))) end)
      assert {part, true} == {part, micro < 5_000_000}
    end
  end
end
