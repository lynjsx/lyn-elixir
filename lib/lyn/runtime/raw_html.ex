defmodule Lyn.Runtime.RawHtml do
  @moduledoc "Wrapper marking a string as trusted pre-escaped HTML."
  defstruct html: ""

  def new(html) when is_binary(html), do: %__MODULE__{html: html}
  def new(%__MODULE__{} = r), do: r
  def new(nil), do: %__MODULE__{html: ""}
  def new(other), do: %__MODULE__{html: to_string(other)}

  defimpl String.Chars do
    def to_string(%{html: html}), do: html
  end
end

defmodule Lyn.Runtime.Handler do
  @moduledoc "Forwarded event handler reference passed from parent island to child component."
  defstruct [:instance_id, :id]

  def new(instance_id, id), do: %__MODULE__{instance_id: instance_id, id: id}

  def attribute(bindings) when is_list(bindings) do
    bindings
    |> Enum.map(fn
      {%__MODULE__{instance_id: inst, id: id}, event} -> "#{inst}:#{id}:#{event}"
      _ -> nil
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end
end
