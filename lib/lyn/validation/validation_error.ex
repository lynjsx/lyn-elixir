defmodule Lyn.Validation.ValidationError do
  @moduledoc """
  HTTP 422 structured validation error carrying per-field error lists.
  """

  defexception [:message, :status, :errors, :data]

  @impl true
  def exception(opts) when is_list(opts) do
    errors = Keyword.fetch!(opts, :errors)

    first_msg =
      errors
      |> Map.values()
      |> List.flatten()
      |> List.first() || "Validation failed."

    msg = Keyword.get(opts, :message, first_msg)

    %__MODULE__{
      message: msg,
      status: 422,
      errors: errors,
      data: %{"errors" => errors}
    }
  end

  def exception(errors) when is_map(errors) do
    exception(errors: errors)
  end
end
