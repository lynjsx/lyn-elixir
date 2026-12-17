defmodule Lyn.Compiler.CompileError do
  @moduledoc "Structured `.lynx` compiler error carrying exact `file`, `line`, `column`, and `offset`."

  defexception [:message, :file, :line, :column, :offset]

  @impl true
  def exception(opts) when is_list(opts) do
    %__MODULE__{
      message: Keyword.fetch!(opts, :message),
      file: Keyword.get(opts, :file, "<eval>"),
      line: Keyword.get(opts, :line, 1),
      column: Keyword.get(opts, :column, 1),
      offset: Keyword.get(opts, :offset, 0)
    }
  end

  def at(source, offset, message, file \\ "<eval>") do
    {line, col} = line_col(source, offset)
    %__MODULE__{message: message, file: file, line: line, column: col, offset: offset}
  end

  def line_col(source, offset) when is_binary(source) and is_integer(offset) do
    prefix = binary_part(source, 0, min(max(0, offset), byte_size(source)))
    lines = String.split(prefix, "\n")
    {length(lines), byte_size(List.last(lines) || "") + 1}
  end
end
