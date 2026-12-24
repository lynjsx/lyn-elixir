defmodule Lyn.Http.LocalVisitor do
  @moduledoc """
  Whether a request comes from this computer, for what only the developer may use: Lyn Studio, source maps, the Admin
  Console without a sign-in, and its quick sign-in.

  A connection from 127.0.0.1 isn't enough: a tunnel (ngrok, cloudflared) or a reverse proxy runs on this computer too,
  and connects from 127.0.0.1 for a visitor anywhere. Most say who they connect for in a header, so every address in such
  a header has to be this computer's as well. The headers can only make a visitor less local: one who connects from
  elsewhere and sends `X-Forwarded-For: 127.0.0.1` stays remote.

  What passes on no address can't be told from a local browser: raw TCP (`ssh -R`, `ngrok tcp`), and a proxy that isn't
  set to send `X-Forwarded-For`, such as nginx with only `proxy_pass`.
  """

  # How the names of the headers end in which proxies pass on the visitor's address (X-Forwarded-For, X-Real-IP,
  # CF-Connecting-IP, True-Client-IP, X-Original-Forwarded-For), in the order in which they are looked at
  @address_headers ["forwarded-for", "real-ip", "connecting-ip", "client-ip"]

  @doc """
  `peer` is the address that connected (`request.raw_peer`), never one from a header; `headers` is a map or a list of
  name and value.
  """
  def local?(peer, headers), do: loopback?(peer) and remote_header(headers) == nil

  @doc "The first header that says the request was made for someone elsewhere, as \"Name: value\", or nil."
  def remote_header(headers) do
    # X_Forwarded_For and X.Forwarded.For are X-Forwarded-For to CGI-style servers, so to this too
    named = for {name, value} <- headers, do: {header_name(to_string(name)), value |> to_string() |> blank_trim()}
    host = Enum.find_value(named, fn {name, value} -> if name == "host", do: host_name(value) end)

    Enum.find_value(@address_headers ++ ["forwarded", "x-forwarded-host"], fn known ->
      Enum.find_value(named, fn {name, value} ->
        if (name == known or (known in @address_headers and String.ends_with?(name, "-" <> known))) and remote_value?(known, value, host),
          do: "#{title(name)}: #{shown(value)}"
      end)
    end)
  end

  @doc "For a refusal: which header told, when one did. Otherwise nothing."
  def reason(headers) do
    case remote_header(headers) do
      nil ->
        ""

      header ->
        ". This request is from another computer, or came through a proxy or tunnel (#{header}): open it at localhost," <>
          " on the port `lynx serve` shows"
    end
  end

  @doc "Whether `address` is this computer's: 127.0.0.0/8 or ::1, also written ::ffff:127.0.0.1, or `localhost`."
  def loopback?(address) when is_binary(address) do
    address = address |> blank_trim() |> String.downcase()

    case if(address == "localhost", do: {127, 0, 0, 1}, else: parse_ip(address)) do
      {127, _, _, _} -> true
      {0, 0, 0, 0, 0, 0, 0, 1} -> true
      {0, 0, 0, 0, 0, 0xFFFF, high, _} -> div(high, 256) == 127
      _ -> false
    end
  end

  def loopback?(_), do: false

  @doc "Whether a `Host` header names this computer: localhost, *.localhost, 127.0.0.1 or [::1], with any port."
  def local_host?(host) when is_binary(host) do
    case host_name(host) do
      nil -> false
      name -> name == "localhost" or String.ends_with?(name, ".localhost") or loopback?(name)
    end
  end

  def local_host?(_), do: false

  @doc "Whether `text` is an IP address, written in full: 127.1 and 0x7f.0.0.1 aren't, whatever inet makes of them."
  def ip?(text) when is_binary(text), do: parse_ip(text) != nil

  @doc """
  The name in a `Host` header, lowercased, without its port or IPv6 brackets: "[::1]:8080" is "::1". Nil when it is no
  name with maybe a port: `localhost:80@evil.example` and `[::1].evil.example` name nothing.
  """
  def host_name(host) when is_binary(host) do
    # (only blanks are cut off: a NUL stays, and makes it no name)
    host = host |> blank_trim() |> String.downcase()

    case Regex.run(~r/\A(?:\[([^\[\]]*)\](?::\d*)?|([^:]*:[^:]*:.*)|([\w\-\x80-\xff][\w.\-\x80-\xff]*)(?::\d*)?)\z/, host) do
      [_, "", "", name] -> name
      [_, "", bare] -> address6(bare)
      [_, bracketed] -> address6(bracketed)
      nil -> nil
    end
  end

  def host_name(_), do: nil

  defp address6(text), do: if(String.contains?(text, ":") and ip?(text), do: text)

  # A header's name with every character other than letters and digits read as `-`, in lower case
  defp header_name(name), do: for(<<c <- String.downcase(name)>>, into: "", do: if(c in ?a..?z or c in ?0..?9, do: <<c>>, else: "-"))

  defp remote_value?("forwarded", value, host),
    do: not pairs?(value) or value |> forwarded("for") |> remote_hop?() or value |> forwarded("host") |> other_host?(host)

  defp remote_value?("x-forwarded-host", value, host), do: value |> String.split(",") |> other_host?(host)

  defp remote_value?(_address_header, value, _host), do: value |> String.split(",") |> remote_hop?()

  # A tunnel that asks for localhost here tells the name the visitor used
  defp other_host?(names, host) do
    names |> Enum.map(&bare/1) |> Enum.any?(fn name -> name != "" and not local_host?(name) and (host == nil or host_name(name) != host) end)
  end

  # The address alone, 192.0.2.1:4711 or [2001:db8::1]:4711. Anything more isn't an address ("unknown", "_hidden"), and
  # counts as remote: a quote the visitor left open can swallow what the proxy added after it
  defp remote_hop?(hops) do
    Enum.any?(hops, fn hop ->
      hop = bare(hop)

      address =
        case Regex.run(~r/\A(?:\[([^\[\]]+)\]|([^:\[\]]+))(?::\d+)?\z/, hop) do
          [_, "", plain] -> plain
          [_, bracketed] -> bracketed
          nil -> hop
        end

      hop != "" and not loopback?(address)
    end)
  end

  # Whether a Forwarded header reads as name=value pairs from end to end. The visitor sends the first part of it, and a proxy
  # adds the rest: what doesn't read (`proto=https for=203.0.113.9`) could hide that
  defp pairs?(value), do: Regex.match?(~r/\A(?:[\s;,]*[\w!#$%&'*+.^`|~-]+\s*=\s*(?:"[^"]*"|[^\s";,]*)\s*(?=[;,]|\z))*[\s;,]*\z/, value)

  # The for= or host= values of a Forwarded header (RFC 7239), each up to the next separator: what follows an address
  # (`for=127.0.0.1 for=203.0.113.9`, `for="127.0.0.1"x`) belongs to it, and makes it unreadable
  defp forwarded(value, "for"), do: values(~r/(?:\A|[;,])\s*for\s*=\s*([^;,]*)/i, value)
  defp forwarded(value, "host"), do: values(~r/(?:\A|[;,])\s*host\s*=\s*([^;,]*)/i, value)

  defp values(pattern, value), do: pattern |> Regex.scan(value) |> Enum.map(fn [_, found] -> found end)

  # (written in full: 127.1 and 0x7f.0.0.1 are no addresses here, whatever inet makes of them)
  defp parse_ip(text) do
    if Regex.match?(~r/\A(?:(?:0|[1-9]\d{0,2})(?:\.(?:0|[1-9]\d{0,2})){3}|[0-9a-fA-F:.]*:[0-9a-fA-F:.]*)\z/, text) do
      case :inet.parse_strict_address(String.to_charlist(text)) do
        {:ok, address} -> address
        _ -> nil
      end
    end
  end

  defp blank_trim(text), do: String.replace(text, ~r/\A[ \t]+|[ \t]+\z/, "")
  # (without the pair of quotes around it: one that is only opened stays, and makes it unreadable)
  defp bare(text), do: Regex.replace(~r/\A"(.*)"\z/s, blank_trim(text), "\\1") |> blank_trim()
  defp title(name), do: name |> String.split("-") |> Enum.map_join("-", &String.capitalize/1)

  defp shown(value) do
    text = String.replace_invalid(value)
    if String.length(text) > 100, do: String.slice(text, 0, 100) <> "...", else: text
  end
end
