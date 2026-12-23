defmodule Lyn.RequestAndHelpersTest do
  @moduledoc "What a request says, attempts that are counted, and the functions every .lynx file has."
  use ExUnit.Case, async: false

  alias Lyn.Auth.{FileTokenRevocations, RateLimiter}
  alias Lyn.Http.Request
  alias Lyn.Runtime.Helpers
  alias Lyn.State
  alias Lyn.Test.DevApp

  setup do
    DevApp.reset()
    RateLimiter.reset()

    on_exit(fn ->
      DevApp.reset()
      RateLimiter.reset()
      Request.reset_trusted_proxies()
    end)
  end

  describe "a request" do
    test "gives a value from its form, its JSON or its address, in that order" do
      form = Request.new(uri: "/a?x=1&y=2&z", headers: %{"Content-Type" => "application/x-www-form-urlencoded"}, body: "x=form+1&e=%C3%A9")
      assert Enum.map(~w(x y z e), &Request.input(form, &1)) == ["form 1", "2", "", "é"]
      assert Request.input(form, :none, 5) == 5
      json = Request.new(query: %{x: "q"}, body: ~s({"x": {"a": 1}}))
      assert Request.input(json, "x") == %{"a" => 1}
      for body <- ["", "[1]", "{", String.duplicate("[", 70) <> String.duplicate("]", 70)], do: assert(Request.json(Request.new(body: body)) == nil)
      assert Request.new(form: %{a: 1}, files: %{}).form == %{"a" => 1}
      assert Request.max_multipart_parts() == 1000
    end

    test "has the path that was asked for" do
      for {uri, path} <- [{"/a/b?c", "/a/b"}, {"//a.example/x", "//a.example/x"}, {"http://a.example/x?y", "/x"}, {"https://a.example", "/"}, {"a", "/a"}, {"/a#b", "/a"}], do: assert({uri, path} == {uri, Request.path_of(uri)})
    end

    test "has a bearer token and things that middleware kept" do
      token = &Request.bearer_token(Request.new(headers: &1))
      assert {token.(%{}), token.(%{"Authorization" => "bearer  a.b "}), token.(%{"Authorization" => "Basic x"})} == {nil, "a.b", nil}
      request = Request.with_attr(Request.new(), :user, 1)
      assert {Request.attr(request, :user), Request.attr(request, :none), Request.attr(request, :none, 2)} == {1, nil, 2}
    end

    test "is from the same site when name and port are" do
      for {origin, host, same} <- [
            {"https://a.example", "a.example", true}, {"https://A.example:443", "a.example", true}, {"http://a.example", "a.example:80", true}, {"https://a.example", "a.example:8443", false},
            {"http://a.example:81", "a.example:81", true}, {"http://b.example", "a.example", false}, {"null", "a.example", false}, {"file://", "a.example", false}, {"http://[::1]:3000", "[::1]:3000", true},
            {"http://[::1]", "[::1]", true}, {"http://a.example", nil, false}, {"http://a.example", "", false}
          ] do
        assert {origin, host, same} == {origin, host, Request.same_origin?(origin, host)}
      end

      for {host, parsed} <- [{"a:1", {"a", 1}}, {"a:x", {"a:x", 9}}, {"[::1]x", {"[::1]x", 9}}, {" a ", {"a", 9}}], do: assert(Request.parse_host_port(host, 9) == parsed)
      cross = &Request.is_cross_site?(Request.new(headers: Map.put(&1, "Host", "a.example")))
      assert Enum.map([%{}, %{"Sec-Fetch-Site" => "cross-site"}, %{"Sec-Fetch-Site" => "same-origin"}, %{"Origin" => "http://b.example"}, %{"Origin" => "http://a.example"}], cross) == [false, true, false, true, false]
    end

    test "has the visitor's address behind proxies that are trusted, and no other's word for it" do
      assert Request.client_ip("192.0.2.1:5000", "1.1.1.1") == "192.0.2.1"
      assert Request.client_ip() == "127.0.0.1"
      Request.trust_proxies(["10.0.0.0/8", "2001:db8::/32", "192.0.2.7"])

      for {peer, forwarded, ip} <- [
            {"10.1.1.1", "9.9.9.9, 1.1.1.1", "1.1.1.1"}, {"10.1.1.1", "1.1.1.1, 10.2.2.2:80, 192.0.2.7", "1.1.1.1"}, {"10.1.1.1", "10.3.3.3", "10.3.3.3"}, {"10.1.1.1", "evil, 10.2.2.2", "10.2.2.2"},
            {"10.1.1.1", " ", "10.1.1.1"}, {"11.1.1.1", "1.1.1.1", "11.1.1.1"}, {"[2001:db8::5]:443", "2001:4860::1", "2001:4860::1"}, {"2001:db9::5", "1.1.1.1", "2001:db9::5"}
          ] do
        assert {peer, forwarded, ip} == {peer, forwarded, Request.client_ip(peer, forwarded)}
      end

      secure = fn peer, proto -> Request.secure?(Request.new(raw_peer: peer, headers: %{"X-Forwarded-Proto" => proto})) end
      assert {secure.("10.1.1.1", "https, http"), secure.("10.1.1.1", "http"), secure.("11.1.1.1", "https")} == {true, false, false}
      assert Request.secure?(Request.new(https: true))
      Request.trust_proxies(["*", "bad/99"])
      assert Request.client_ip("203.0.113.9", "1.1.1.1") == "1.1.1.1"

      # Another service of the app says who the visitor is
      Request.set_mesh_client_ip("198.51.100.4")
      Request.set_mesh_client_ip("not an address")
      assert Request.client_ip("203.0.113.9") == "198.51.100.4"
      Request.set_mesh_client_ip(nil)
      assert Request.client_ip("203.0.113.9") == "203.0.113.9"
    end
  end

  describe "attempts" do
    test "are counted in a folder, for as long as they are meant to, and only the app reads it" do
      dir = Path.join(DevApp.folder(), "limits")
      RateLimiter.use_directory(dir)
      assert Bitwise.band(File.stat!(dir).mode, 0o777) == 0o700
      assert RateLimiter.attempt("a", 2, 60, nil, 100) == {:ok, 1}
      assert RateLimiter.attempt("a", 2, 60, fn -> :ran end, 110) == {:ok, :ran}
      assert RateLimiter.attempt("a", 2, 60, fn -> flunk("over the limit") end, 120) == {:error, 40}
      assert {RateLimiter.too_many_attempts?("a", 2, 120), RateLimiter.remaining("a", 5, 120), RateLimiter.available_in("a", 120)} == {true, 3, 40}
      assert [file] = Path.wildcard(dir <> "/*")
      assert Path.basename(file) =~ ~r/\Arl_[0-9a-f]{64}\.json\z/
      assert Bitwise.band(File.stat!(file).mode, 0o777) == 0o600
      assert RateLimiter.hit("a", 60, 161) == 1
      File.write!(file, "broken")
      assert RateLimiter.remaining("a", 2, 162) == 2
      RateLimiter.clear("a")
      assert Path.wildcard(dir <> "/*") == []
    end

    test "in memory are forgotten from the oldest on, once there are too many" do
      RateLimiter.use_directory(nil)
      max = RateLimiter.max_memory_buckets()
      for n <- 1..10, do: RateLimiter.hit("over#{n}", 1, 100)
      for n <- 1..(max - 5), do: RateLimiter.hit("k#{n}", 60, 105)
      # the ten that are over go first
      assert RateLimiter.memory_bucket_count() < max
      for n <- 1..10, do: RateLimiter.hit("new#{n}", 60, 106)
      assert RateLimiter.memory_bucket_count() == max
      assert {RateLimiter.remaining("k1", 2, 107), RateLimiter.remaining("k#{max - 5}", 2, 107), RateLimiter.remaining("new10", 2, 107)} == {2, 1, 1}
      RateLimiter.clear("new10")
      assert RateLimiter.available_in("new10", 107) == 0
      assert RateLimiter.available_in("new9", 107) == 59
    end

    test "count an IPv6 network as one visitor" do
      assert Enum.map(["2001:db8:1:2:3:4:5:6", "2001:db8:1:2::9", "::ffff:192.0.2.1", "192.0.2.1", "x"], &RateLimiter.address_key/1) == ["2001:DB8:1:2::/64", "2001:DB8:1:2::/64", "192.0.2.1", "192.0.2.1", "x"]
    end
  end

  test "tokens that were taken back are remembered in a folder until they would have ended" do
    dir = Path.join(DevApp.folder(), "revoked")
    store = FileTokenRevocations.new(dir)
    now = System.system_time(:second)
    FileTokenRevocations.put(store, "a", 1, now + 60)
    FileTokenRevocations.put(store, "b", 2, now - 1)
    assert {FileTokenRevocations.get(store, "a"), FileTokenRevocations.get(store, "none")} == {1, nil}
    assert length(File.ls!(dir)) == 2
    assert FileTokenRevocations.get(store, "b") == nil
    FileTokenRevocations.put(store, "c", 3, now - 1)
    File.write!(Path.join(dir, "other"), "not JSON")
    FileTokenRevocations.prune(store)
    assert Enum.sort(["other", Base.encode16(:crypto.hash(:sha256, "a"), case: :lower)]) == Enum.sort(File.ls!(dir))
    assert Bitwise.band(File.stat!(dir).mode, 0o777) == 0o700
    for f <- File.ls!(dir), do: File.write!(Path.join(dir, f), "broken")
    assert FileTokenRevocations.get(store, "a") == nil
    File.rm_rf!(dir)
    assert FileTokenRevocations.prune(store) == :ok
  end

  describe "the functions every .lynx file has" do
    test "write numbers and texts" do
      for {format, args, text} <- [
            {"%d of %s", [3.9, "x"], "3 of x"}, {"%05.1f|%.2f|%f", [2.25, "1.5", nil], "002.3|1.50|0.000000"}, {"%-5s|%5s|%.2s", ["ab", "ab", "abc"], "ab   |   ab|ab"}, {"%x %X %o %%", [255, 255, 8], "ff FF 10 %"},
            {"%3d|%-3d|%03d", [7, 7, 7], "  7|7  |007"}, {"%s %s", ["a"], "a "}, {"%2d", [100], "100"}, {"%s", [:ok], "ok"}
          ] do
        assert {format, text} == {format, Helpers.sprintf(format, args)}
      end

      assert Enum.map([[1234567], [1234.567, 2], [-1234.5, 1, ",", "."], ["12x"], ["x", 1], [nil], [999]], &apply(Helpers, :number_format, &1)) == ["1,234,567", "1,234.57", "-1.234,5", "12", "0.0", "0", "999"]
      assert Enum.map(["Hello, World!", "--", :a_b], &Helpers.slugify/1) == ["hello-world", "general", "a-b"]
      assert Enum.map(["firstName", "order_item-no.", ""], &Helpers.humanize/1) == ["First Name", "Order Item No", ""]
      assert Helpers.escape_html("<a>&\"'") =~ "&lt;a&gt;&amp;&quot;"
      assert {Helpers.json_decode("[1]"), Helpers.json_decode("{"), Helpers.json_encode(%{a: nil})} == {[1], nil, ~s({"a":null})}
    end

    test "reach the app's settings, checks, queue, rights and layers" do
      Lyn.Config.Config.set("shop.name", "Corner")
      assert {Helpers.config(:"shop.name"), Helpers.config("shop.none", 1)} == {"Corner", 1}
      assert Helpers.validate(%{"a" => "1", "b" => 2}, %{"a" => "int"}) == Helpers.validate!(%{"a" => "1", "b" => 2}, %{"a" => "int"})
      assert_raise Lyn.Validation.ValidationError, fn -> Helpers.validate(%{}, %{"a" => "required"}) end
      refute Helpers.isAllowed("cards.view")
      assert Helpers.z_index("base") == Helpers.z_index()
      first = Helpers.z_index_next()
      assert Helpers.z_index_next("modal") > first
      assert Helpers.z_index_current() > first
      Helpers.z_index_release("modal", Helpers.z_index_current())
      assert Helpers.z_index_current("modal") == first
      State.reset_request_state()
    end
  end
end
