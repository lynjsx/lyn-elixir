defmodule Lyn.Http.JsonBody do
  @moduledoc """
  The JSON object that a call to Studio's or the Admin Console's API sends, read field by field. A field of the wrong
  type is a 422 that names it, never a conversion of it.
  """

  defmodule Error do
    @moduledoc "What is wrong with the body. `status` is the answer's."
    defexception [:message, status: 422]
  end

  defstruct fields: %{}

  alias Lyn.Http.Request
  alias Lyn.Runtime.ServerRegistry

  @doc "The request's body; an empty one has no fields (with `required: true`, a 400). Invalid JSON, a list or a value: 400."
  def of(%Request{body: body}, opts \\ []) do
    empty? = String.trim(body) == ""

    cond do
      empty? and Keyword.get(opts, :required, false) -> not_an_object!()
      empty? -> %__MODULE__{}
      true ->
        case decode(body) do
          {:ok, fields} when is_map(fields) -> %__MODULE__{fields: fields}
          _ -> not_an_object!()
        end
    end
  end

  @doc "Whether the field is there, and isn't null."
  def has?(%__MODULE__{fields: fields}, key), do: Map.get(fields, key) != nil

  @doc "Text (or a number, as text). \"\" when it is missing or null."
  def text(%__MODULE__{fields: fields}, key) do
    case Map.get(fields, key) do
      nil -> ""
      value when is_binary(value) -> value
      value when is_number(value) -> to_string(value)
      _ -> wrong!(key, "text")
    end
  end

  @doc "Text alone, no number: \"\" when it is missing or null."
  def only_text(%__MODULE__{fields: fields}, key) do
    case Map.get(fields, key) do
      nil -> ""
      value when is_binary(value) -> value
      _ -> wrong!(key, "text")
    end
  end

  @doc "An id as it was sent, a number or text: \"7\" and 7 can be different ids. nil when it is missing, null or \"\"."
  def id(%__MODULE__{fields: fields}, key \\ "id") do
    case Map.get(fields, key) do
      nil -> nil
      value when is_integer(value) -> value
      value when is_binary(value) -> if String.trim(value) == "", do: nil, else: value
      _ -> wrong!(key, "an id: a whole number or text")
    end
  end

  @doc "The id of a row whose ids count up from 1. nil when it is missing, null, \"\" or 0."
  def row_id(%__MODULE__{} = body, key \\ "id") do
    case id(body, key) do
      nil -> nil
      0 -> nil
      value -> whole(value, 1) || wrong!(key, "a whole number, 1 or more")
    end
  end

  @doc "A whole number, kept between `min` and `max`."
  def number(%__MODULE__{fields: fields}, key, default, min, max) do
    case Map.get(fields, key) do
      nil -> default
      value -> (whole(value, nil) || wrong!(key, "a whole number")) |> max(min) |> min(max)
    end
  end

  @doc "On only for true (or 1): a field that switches something on must not do so by its type."
  def flag(%__MODULE__{fields: fields}, key) do
    case Map.get(fields, key) do
      on when on in [true, 1, "1"] and not is_float(on) -> true
      off when off in [nil, false, 0, "0", ""] and not is_float(off) -> false
      _ -> wrong!(key, "true or false")
    end
  end

  @doc "On for true alone, for what must never be switched on by accident."
  def exact_flag(%__MODULE__{fields: fields}, key) do
    case Map.get(fields, key) do
      true -> true
      off when off in [nil, false] -> false
      _ -> wrong!(key, "true or false")
    end
  end

  @doc "A list of texts (or numbers, as text). [] when it is missing or null."
  def texts(%__MODULE__{fields: fields}, key) do
    list(fields, key, "a list of texts", fn
      value when is_binary(value) -> value
      value when is_number(value) -> to_string(value)
      _ -> nil
    end)
  end

  @doc "A list of row ids."
  def row_ids(%__MODULE__{fields: fields}, key), do: list(fields, key, "a list of whole numbers, 1 or more", &whole(&1, 1))

  defp list(fields, key, what, read) do
    case Map.get(fields, key) do
      nil -> []
      values when is_list(values) -> Enum.map(values, fn value -> read.(value) || wrong!(key, what) end)
      _ -> wrong!(key, what)
    end
  end

  # A whole number, also as text: "12", but not "12 ", "1.0" or "012"
  defp whole(value, min) when is_integer(value), do: if(min == nil or value >= min, do: value)

  defp whole(value, min) when is_binary(value) do
    if Regex.match?(~r/\A(?:0|-?[1-9]\d{0,18})\z/, value), do: whole(String.to_integer(value), min)
  end

  defp whole(_, _), do: nil

  defp decode(body) do
    if ServerRegistry.json_depth(body) > 64, do: :error, else: JSON.decode(body)
  rescue
    _ -> :error # (such as a number that no float can hold)
  end

  defp not_an_object!, do: raise(Error, message: "Send a JSON object", status: 400)
  defp wrong!(key, what), do: raise(Error, message: "\"#{key}\" must be #{what}")
end
