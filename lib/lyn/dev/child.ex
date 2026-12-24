defmodule Lyn.Dev.Child do
  @moduledoc """
  Starts another Erlang than this one, for what mustn't run here: the demo of a component from GitHub (`Lyn.Ui.RemoteDemo`),
  and a task that Studio's Run now starts (`Lyn.Dev.RunNow`). Without the `erl` script, which needs a shell and its tools:
  erlexec gets from its environment what that script would work out.
  """

  @doc "Erlang's own folder."
  def root, do: :code.root_dir() |> to_string() |> Path.expand()

  defp bin, do: Path.join([root(), "erts-#{:erlang.system_info(:version)}", "bin"])

  @doc "The program that starts an Erlang."
  def program, do: Path.join(bin(), "erlexec")

  @doc "All programs that an Erlang which starts no others is made of."
  def programs, do: for(name <- ~w(erlexec beam.smp erl_child_setup), do: Path.join(bin(), name))

  @doc """
  What erlexec needs to know, `{name, value}`; `false` takes a variable away that was meant for this Erlang: a second one with
  its node name can't start.
  """
  def environment do
    unset = for name <- ~w(ERL_FLAGS ERL_AFLAGS ERL_ZFLAGS ERL_ROOTDIR ERL_LIBS ELIXIR_ERL_OPTIONS), System.get_env(name) != nil, do: {name, false}
    [{"ROOTDIR", root()}, {"BINDIR", bin()}, {"EMU", "beam"}, {"PROGNAME", "erl"}] ++ unset
  end

  @doc """
  A new folder that only this user can open, in the computer's temporary one, for a program of this kind. The folders of
  servers that were killed go: each has its server's process id in its name.
  """
  def folder(kind) do
    temporary = System.tmp_dir!()

    for name <- File.ls!(temporary), [_, pid] <- [Regex.run(~r/\Alyn-#{kind}-([0-9]+)-[0-9a-f]{24}\z/, name)], pid != System.pid(), not running?(pid) do
      left = Path.join(temporary, name)
      # (a demo's folder is read only)
      _ = File.chmod(left, 0o700)
      File.rm_rf(left)
    end

    folder = Path.join(temporary, "lyn-#{kind}-#{System.pid()}-#{Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)}")
    File.mkdir!(folder)
    File.chmod!(folder, 0o700)
    folder
  end

  # (a name with digits only: nothing of it means something to the shell)
  defp running?(pid), do: :os.cmd(~c"kill -0 #{pid} 2>&1") == [] or :os.cmd(~c"ps -p #{pid} -o pid=") != []

  @doc "Names and values as `Port.open/2` takes them."
  def for_port(environment), do: for({name, value} <- environment, do: {to_charlist(name), if(value != false, do: to_charlist(value), else: false)})

  @doc """
  In the other Erlang: a process that takes what is printed (a group leader, or `:user`), and gives it to a file descriptor
  (1 or 2) or drops it (`nil`). Unlike Erlang's own, it doesn't end the program when nobody reads the other end of the pipe
  any more.
  """
  def printer(descriptor) do
    spawn(fn ->
      Process.flag(:trap_exit, true)
      print(if descriptor, do: Port.open({:fd, descriptor, descriptor}, [:out, :binary]))
    end)
  end

  defp print(port) do
    receive do
      {:io_request, from, as, request} ->
        send(from, {:io_reply, as, printed(request, port)})
        print(port)

      {:EXIT, ^port, _} ->
        print(nil)

      _ ->
        print(port)
    end
  end

  defp printed({:put_chars, _, chars}, port), do: out(chars, port)

  defp printed({:put_chars, _, module, name, arguments}, port) do
    out(apply(module, name, arguments), port)
  catch
    _, _ -> {:error, name}
  end

  defp printed({:requests, requests}, port), do: Enum.reduce(requests, :ok, fn request, last -> if last == :ok, do: printed(request, port), else: last end)
  defp printed({:setopts, _}, _), do: :ok
  defp printed(:getopts, _), do: [binary: true, encoding: :unicode]
  defp printed(_, _), do: {:error, :enotsup}

  defp out(chars, port) do
    case :unicode.characters_to_binary(chars) do
      text when is_binary(text) ->
        try do
          if port, do: Port.command(port, text)
        rescue
          # (the pipe is closed)
          ArgumentError -> false
        end

        :ok

      _ ->
        {:error, :put_chars}
    end
  end
end
