defmodule Lyn.Runtime.RpcError do
  @moduledoc """
  Safe user-facing RPC/Endpoint exception with HTTP status (400..599) and optional structured data.
  """

  defexception [:message, :status, :data]

  @impl true
  def exception(opts) when is_list(opts) do
    msg = Keyword.get(opts, :message, "Bad request")
    status = Keyword.get(opts, :status, 400)
    data = Keyword.get(opts, :data, nil)

    if not is_integer(status) or status < 400 or status > 599 do
      raise ArgumentError, "RpcError status must be between 400 and 599, got #{inspect(status)}"
    end

    %__MODULE__{message: msg, status: status, data: data}
  end

  def exception(msg) when is_binary(msg) do
    %__MODULE__{message: msg, status: 400, data: nil}
  end

  def new(message, status \\ 400, data \\ nil) do
    exception(message: message, status: status, data: data)
  end
end
