# mix run test/fixtures/render_conditions.exs out.json   The pages of conditions.exs as the server renders them
Code.require_file("conditions.exs", __DIR__)
alias Lyn.Testing.{AppTester, TestResponse}
[out | only] = System.argv()
dir = Path.join(System.tmp_dir!(), "lyn_cond_#{System.unique_integer([:positive])}_#{System.pid()}")

try do
  Lyn.Fixtures.Conditions.write_app(dir)
  proj = Lyn.Project.from_dir(dir)
  errors = Lyn.Project.boot(proj).errors
  if errors != [], do: raise(Enum.map_join(errors, "\n", &"#{Path.basename(&1.file)}:#{&1.line}: #{&1.message}"))
  t = AppTester.new(Lyn.Http.App.new(proj))

  clicks = for {name, _, _, want} <- Lyn.Fixtures.Conditions.handlers(), into: %{}, do: {name, want}

  pages =
    for {group, name, _} <- Lyn.Fixtures.Conditions.all(), only == [] or name in only do
      html = for admin <- [false, true], do: for(n <- 0..3, do: t |> AppTester.get("#{Lyn.Fixtures.Conditions.path(name)}?admin=#{admin}&start=#{n}") |> TestResponse.assert_ok!() |> TestResponse.body())
      %{name: name, group: group, guest: hd(html), admin: List.last(html), click: clicks[name]}
    end

  File.write!(out, JSON.encode!(pages))
after
  File.rm_rf!(dir)
end
