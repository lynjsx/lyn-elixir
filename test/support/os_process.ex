defmodule Lyn.Test.OsProcess do
  @moduledoc "Commands that run as they do for a user: in a process of their own, which is stopped with the test."

  def start(path, args, opts \\ []) do
    env = for {k, v} <- Keyword.get(opts, :env, []), do: {String.to_charlist(k), if(v, do: String.to_charlist(v), else: false)}
    port = Port.open({:spawn_executable, path}, [:binary, :exit_status, :stderr_to_stdout, args: args, env: env])
    {:os_pid, pid} = Port.info(port, :os_pid)
    ExUnit.Callbacks.on_exit(fn -> System.cmd("kill", ["-KILL", "#{pid}"], stderr_to_stdout: true) end)
    %{port: port, pid: pid}
  end

  def signal(%{pid: pid}, name), do: System.cmd("kill", ["-#{name}", "#{pid}"], stderr_to_stdout: true)

  @doc "What it wrote until `text` came, or until it ended."
  def output(%{port: port} = os, text, so_far \\ "", wait \\ 60_000) do
    if text != :exit and so_far =~ text do
      so_far
    else
      receive do
        {^port, {:data, data}} -> output(os, text, so_far <> data, wait)
        {^port, {:exit_status, status}} -> {:exit, status, so_far}
      after
        wait -> raise "Waited for #{inspect(text)}, and got:\n#{so_far}"
      end
    end
  end

  def alive?(pid), do: match?({_, 0}, System.cmd("kill", ["-0", "#{pid}"], stderr_to_stdout: true))

  def wait_until(fun, left \\ 100) do
    cond do
      fun.() -> true
      left == 0 -> false
      true -> Process.sleep(100) && wait_until(fun, left - 1)
    end
  end

  def free_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end

  def get(url, headers \\ []) do
    headers = for {k, v} <- headers, do: {String.to_charlist(k), String.to_charlist(v)}

    case :httpc.request(:get, {String.to_charlist(url), headers}, [timeout: 5_000, autoredirect: false], body_format: :binary) do
      {:ok, {{_, status, _}, headers, body}} -> {status, Map.new(headers, fn {k, v} -> {to_string(k), to_string(v)} end), body}
      {:error, reason} -> {:error, reason}
    end
  end
end
