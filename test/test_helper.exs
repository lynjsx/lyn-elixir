# What the framework keeps in the computer's temporary folder goes to one that is removed at the end
folder = Path.join(System.tmp_dir!(), "lyn-elixir-tests-#{System.pid()}")
File.mkdir_p!(folder)
System.put_env("TMPDIR", folder)
ExUnit.after_suite(fn _ -> File.rm_rf!(folder) end)

ExUnit.start()
