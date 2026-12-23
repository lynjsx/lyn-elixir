defmodule Lyn.RedirectsTest do
  @moduledoc "Where a redirect may lead, for a page's and for an endpoint's: this site, unless the app says that another one is meant."
  use ExUnit.Case, async: false

  alias Lyn.Http.{App, Request, Response}
  alias Lyn.{Page, Project}
  alias Lyn.Routing.Redirect
  alias Lyn.State
  alias Lyn.Test.{DevApp, Http}

  @site %{"host" => "shop.example:8080"}

  # What a browser that is told to go to `url` by this site does: it is sent there, or the app gets an error
  defp by_page(url, opts) do
    Page.redirect(url, opts)
  rescue
    redirect in Redirect ->
      Redirect.refuse_other_site!(redirect, "shop.example:8080")
      {redirect.status, redirect.url}
  end

  defp by_response(url, opts) do
    State.pput(:lyn_req_current, Request.new(headers: @site))
    response = Response.redirect(url, opts)
    {response.status, response.headers["Location"]}
  after
    State.pdelete(:lyn_req_current)
  end

  defp ways, do: [&by_page/2, &by_response/2]

  test "an address of this site is sent as it is" do
    for go <- ways(), url <- ["/", "/thanks?a=1#b", "?tab=2", "#top", "about", "./a", "../a", "", "/a//b", "/a:b", "/a b", "/ž", "http://shop.example:8080/x", "https://SHOP.example/x", "//shop.example/x", "/x?next=https://other.example/"] do
      assert {302, url} == go.(url, [])
    end

    for go <- ways(), do: assert({303, "/thanks"} == go.("/thanks", status: 303))
    assert %Response{status: 301, headers: %{"Location" => "/x", "X-A" => "1"}} = Response.redirect("/x", 301, %{"X-A" => "1"})
    assert %Response{status: 302, headers: %{"Location" => "/x", "X-A" => "1"}} = Response.redirect("/x", headers: %{"X-A" => "1"})
  end

  test "one that a browser reads as another site's isn't sent, however it is written" do
    others =
      for between <- ["\t", "\n", "\r", "\r\n", "\0", "\d", "\v"], form <- ["/#{between}/other.example", "#{between}//other.example", "ht#{between}tp://other.example", "/x#{between}", "/x\r\nSet-Cookie: a=b"], do: form

    others =
      others ++
        [
          "https://other.example/", "HTTPS://other.example", "//other.example", "///other.example", "////other.example", "/\\other.example", "\\\\other.example", "\\/other.example", "/\\/other.example",
          "http:/other.example", "http:other.example", "http:\\\\other.example", "https:/\\other.example", " https://other.example", " //other.example", " /x",
          "javascript:alert(1)", "data:text/html,x", "mailto:a@other.example", "x-app:open", "http://", "http://shop.example@other.example/", "http://shop.example.other.example/",
          "http://other.example\\@shop.example/", "http://other.example#@shop.example/", "http://other.example?shop.example", "http://[::1]/", "http://shop.example%2f@other.example/"
        ]

    for go <- ways(), url <- others do
      assert_raise ArgumentError, ~r/control characters|unsafe redirect|cross-site/, fn -> go.(url, []) end
    end
  end

  test "another site only when that is said, and never with a control character" do
    for go <- ways() do
      assert {303, "https://pay.example/x?y=1"} == go.("https://pay.example/x?y=1", external: true, status: 303)
      assert_raise ArgumentError, ~r/external: true/, fn -> go.("https://pay.example/x", external: false) end
      assert_raise ArgumentError, ~r/control characters/, fn -> go.("https://pay.example/\r\nX: 1", external: true) end
    end

    # Outside a request nobody knows the site's own name
    assert_raise ArgumentError, ~r/cross-site/, fn -> Response.redirect("http://shop.example/") end
    assert %Response{status: 302} = Response.redirect("/x")
  end

  describe "over a real connection" do
    setup do
      DevApp.reset()
      on_exit(&DevApp.reset/0)

      dir =
        DevApp.folder(%{
          "lyn.json" => ~s({"sources": {"ui": "RedirTest.Ui"}}),
          "ui/pages/go.lynx" => "def Go(next \\\\ \"/\") do\n  Page.redirect(next)\n  <p>x</p>\nend\n",
          "ui/api/go.lynx" => """
          @route "/api/go", method: :get
          def go(request :: Request) do
            Response.redirect(request.query["next"])
          end

          @route "/api/by_hand", method: :get
          def by_hand(request :: Request) do
            %{Response.text("x", 302) | headers: %{"location" => request.query["next"], "X-Name" => "Čapek \u{10A}Set-Cookie: a=b"}}
          end
          """
        })

      project = Project.from_dir(dir)
      Project.boot(project)
      app = App.new(project)
      {:ok, app: app, address: DevApp.serve(app)}
    end

    defp named(headers, name), do: for(line <- headers, [key, value] = String.split(line, ": ", parts: 2), String.downcase(key) == name, do: value)

    test "a redirect's address is ASCII, one line, and on this site", %{address: address, app: app} do
      for path <- ["/go", "/api/go", "/api/by_hand"] do
        for {next, sent} <- [{"/%C4%AF/other.example", "/%C4%AF/other.example"}, {"/%C4%8D%C4%8ASet-Cookie:a=b", "/%C4%8D%C4%8ASet-Cookie:a=b"}, {"/a%20b%25C4", "/a%20b%C4"}, {"/%C5%BE?q=%F0%9F%98%80", "/%C5%BE?q=%F0%9F%98%80"}] do
          assert {302, headers, _} = Http.ask(address, "#{path}?next=#{next}")
          assert named(headers, "location") == [sent]
          refute Enum.any?(headers, &(&1 =~ ~r/\Aset-cookie: *a=b/i))
          assert Enum.all?(headers, &String.valid?/1)
        end

        for bad <- ["/%00x", "/x%0D%0ASet-Cookie:%20a=b", "/%09/other.example", "/%0A/other.example"] do
          ExUnit.CaptureIO.capture_io(:stderr, fn -> send(self(), {:answer, Http.ask(address, "#{path}?next=#{bad}")}) end)
          assert_received {:answer, {status, headers, _}}

          if path == "/api/by_hand" do
            # (written by hand it isn't looked at, only made harmless)
            assert status == 302
            assert [location] = named(headers, "location")
            assert location =~ ~r/\A[\x21-\x7e]+\z/
          else
            assert status == 500, bad
            assert named(headers, "location") == []
          end

          refute Enum.any?(headers, &(&1 =~ ~r/\Aset-cookie: *a=b/i))
        end
      end

      # Other headers are whole characters, not cut ones
      {_, headers, _} = Http.ask(address, "/api/by_hand?next=/")
      assert named(headers, "x-name") == ["Čapek \u{10A}Set-Cookie: a=b"]

      assert Response.header(App.handle(app, Request.new(uri: "/api/go?next=/%C4%AF")), "location") == "/į"
    end
  end

  test "the site's own name with IPv6" do
    same = fn url, host -> Redirect.refuse_other_site!(Redirect.exception(url: url), host) end
    assert :ok == same.("http://[::1]:8080/x", "[::1]:8080")
    assert :ok == same.("http://[::1]/x", "[::1]:8080")
    assert_raise ArgumentError, fn -> same.("http://[::2]/x", "[::1]:8080") end
    assert_raise ArgumentError, fn -> same.("http://[/x", "[::1]:8080") end
  end
end
