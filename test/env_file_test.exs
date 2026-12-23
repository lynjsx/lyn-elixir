defmodule Lyn.EnvFileTest do
  @moduledoc "How .env is read, however it was saved: a line that isn't understood would run a production app as in development."
  use ExUnit.Case, async: false

  test ".env: production is read as that with a comment, export, a BOM, Windows line endings or a letter outside UTF-8 near it" do
    dir = Path.join(System.tmp_dir!(), "lyn_env_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir); Lyn.Config.Env.reset() end)
    bom = <<0xEF, 0xBB, 0xBF>>
    file = Path.join(dir, ".env")

    for text <- [
          "APP_ENV=production # x", ~s(APP_ENV="production" # x), "APP_ENV='production' # x", ~s(APP_ENV = "production"\t# x), "export APP_ENV=production",
          ~s(export APP_ENV="production" # x), bom <> "APP_ENV=production\nB=1", bom <> ~s(APP_ENV="production" # x), "A=1\r\nAPP_ENV=production\r\nB=1\r\n",
          ~s(A=1\r\nAPP_ENV="production" # x\r\nB=1\r\n), "# Caf\xE9\nAPP_ENV=production # Caf\xE9\n", ~s(APP_ENV="production" # Caf\xE9)
        ] do
      Lyn.Config.Env.reset()
      File.write!(file, text)
      Lyn.Config.Env.load(file)
      assert Lyn.Config.Env.is_production?(), inspect(text)
    end
  end
end
