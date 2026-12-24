defmodule Lyn.Dev.Gate do
  @moduledoc """
  What Studio, hot reloading and the Admin Console ask of a request before they look at who sent it: a `Host` that DNS
  rebinding can't use, and no sign that another site's page sent it. `Lyn.Http.LocalVisitor` says who is the developer.

  Every answer here is plain about bytes that aren't text: such a header is refused, never an error of the server.
  """

  alias Lyn.Config.Env
  alias Lyn.Http.{LocalVisitor, Request}

  @doc "The host names a developer allowed: an option of the app, and an environment variable or .env line with commas."
  def allowed_names(option, variable) do
    [List.wrap(option), names_in(Env.raw(variable)), names_in(System.get_env(variable))]
    |> Enum.concat()
    |> Enum.map(&LocalVisitor.host_name(to_string(&1)))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp names_in(text) when is_binary(text), do: String.split(text, ",", trim: true)
  defp names_in(_), do: []

  @doc """
  The `Host` of a request that isn't answered, as text to show, or nil when it is fine: one of `allowed`, or with
  `numbers: true` also localhost, *.localhost and any IP address. Those can't be another site's name for this computer. A
  request without `Host` doesn't come from a browser.
  """
  def refused_host(%Request{} = req, allowed, opts \\ []) do
    host = Request.header(req, "host", "")
    name = LocalVisitor.host_name(host)

    cond do
      String.trim(host, " ") |> String.trim("\t") == "" -> nil
      name != nil and name in allowed -> nil
      name != nil and Keyword.get(opts, :numbers, false) and unmovable?(name) -> nil
      true -> (name || host) |> String.replace_invalid() |> String.replace(<<0>>, "\uFFFD") |> String.slice(0, 200)
    end
  end

  defp unmovable?(name), do: name == "localhost" or String.ends_with?(name, ".localhost") or LocalVisitor.ip?(name)

  @doc "Whether the browser says that another site sent the request, or says what no browser does."
  def from_other_site?(%Request{} = req), do: site(req) not in ["", "same-origin", "same-site", "none"]

  @doc "Whether the browser says, or doesn't deny, that this site's own page or the user sent the request."
  def from_own_page?(%Request{} = req), do: site(req) in ["", "same-origin", "none"]

  @doc "Whether the browser says so: the header has to be there."
  def same_origin_frame?(%Request{} = req), do: site(req) == "same-origin"

  @doc """
  Whether the request is one that a script of this site's own page made: no link, form, picture or frame, and no other
  site. A browser says so in `Sec-Fetch-Site`, `-Mode` and `-Dest`, which no page can write itself. At an address that
  isn't https or localhost it leaves those out: then an `Origin` that is this host has to say it, and a GET, which has
  none there, counts when it asks for no page (`sameSite` cookies don't come along with what another site embeds).
  """
  def script_of_own_page?(%Request{} = req) do
    fetch = fn name -> req |> Request.header("sec-fetch-" <> name, "") |> String.trim() |> String.downcase() end
    origin = Request.header(req, "origin")

    cond do
      origin != nil and not same_origin?(origin, Request.header(req, "host", "")) -> false
      site(req) != "" or fetch.("mode") != "" -> site(req) == "same-origin" and fetch.("mode") in ["cors", "same-origin"] and fetch.("dest") in ["", "empty"]
      req.method in ["GET", "HEAD"] -> not (req |> Request.header("accept", "") |> String.downcase() |> String.contains?(["html", "image/"]))
      true -> origin != nil
    end
  end

  defp site(req), do: req |> Request.header("sec-fetch-site", "") |> String.replace(~r/\A[ \t]+|[ \t]+\z/, "") |> String.downcase()

  @doc "Whether the request has an `Origin` that isn't this host. `null` (a file, a sandboxed frame) is left to the other checks."
  def other_origin?(%Request{} = req) do
    case Request.header(req, "origin") do
      nil -> false
      "null" -> false
      origin -> not same_origin?(origin, Request.header(req, "host", ""))
    end
  end

  @doc "Whether an `Origin` and a `Host` name the same host and port."
  def same_origin?(origin, host) do
    with [_, scheme, name | port] <- Regex.run(~r/\A([a-z][a-z0-9+.-]*):\/\/(\[[0-9a-f:.]+\]|[^\/?#@\[\]:\x00-\x20]+)(?::(\d{1,5}))?\/?\z/i, origin),
         [_, host_name | host_port] <- Regex.run(~r/\A(\[[0-9a-f:.]+\]|[^\/?#@\[\]:\x00-\x20]+)(?::(\d{1,5}))?\z/i, String.trim(host)) do
      usual = if String.downcase(scheme) == "https", do: "443", else: "80"
      String.downcase(name) == String.downcase(host_name) and (List.first(port) || usual) == (List.first(host_port) || usual)
    else
      _ -> false
    end
  end
end
