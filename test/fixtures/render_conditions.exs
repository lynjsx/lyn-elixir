# mix run test/fixtures/render_conditions.exs out.json   The pages of conditions.exs as the server renders them
Code.require_file("conditions.exs", __DIR__)
[out | only] = System.argv()
dir = Path.join(System.tmp_dir!(), "lyn_cond_#{System.unique_integer([:positive])}_#{System.pid()}")

try do
  File.write!(out, JSON.encode!(Lyn.Fixtures.Conditions.rendered(dir, only)))
after
  File.rm_rf!(dir)
end
