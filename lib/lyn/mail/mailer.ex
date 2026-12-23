defmodule Lyn.Mail.Message do
  @moduledoc """
  RFC 5322 MIME email builder with strict header-injection rejection (H-08),
  RFC 2047 UTF-8 display-name encoding, `.lynx` component HTML rendering + auto plain-text fallback,
  and attachment support.
  """

  alias Lyn.Runtime.ComponentRegistry

  defstruct from: nil,
            reply_to: nil,
            to: [],
            cc: [],
            bcc: [],
            subject: "",
            text: nil,
            html: nil,
            headers: %{},
            attachments: []

  def make, do: %__MODULE__{}

  def from(%__MODULE__{} = m, email, name \\ nil), do: %{m | from: addr!(email, name)}
  def reply_to(%__MODULE__{} = m, email, name \\ nil), do: %{m | reply_to: addr!(email, name)}
  def to(%__MODULE__{} = m, email, name \\ nil), do: %{m | to: m.to ++ [addr!(email, name)]}
  def cc(%__MODULE__{} = m, email, name \\ nil), do: %{m | cc: m.cc ++ [addr!(email, name)]}
  def bcc(%__MODULE__{} = m, email, name \\ nil), do: %{m | bcc: m.bcc ++ [addr!(email, name)]}
  def subject(%__MODULE__{} = m, s), do: %{m | subject: clean_header!(s)}
  def text(%__MODULE__{} = m, t), do: %{m | text: to_string(t)}
  def html(%__MODULE__{} = m, h), do: %{m | html: to_string(h)}

  def component(%__MODULE__{} = m, component_name, props \\ %{}) do
    rendered = ComponentRegistry.render(to_string(component_name), props) |> to_string()
    m = %{m | html: rendered}

    if is_nil(m.text) do
      plain =
        rendered
        |> String.replace(~r/<br\s*\/?>|<\/(?:p|div|tr|li|h[1-6])>/i, "\n")
        |> String.replace(~r/<[^>]+>/, "")
        |> String.replace("&amp;", "&")
        |> String.replace("&lt;", "<")
        |> String.replace("&gt;", ">")
        |> String.replace("&quot;", "\"")
        |> String.replace("&#039;", "'")
        |> String.split("\n")
        |> Enum.map_join("\n", &String.trim_trailing/1)
        |> String.trim()

      %{m | text: plain}
    else
      m
    end
  end

  @doc """
  Adds a header. One of the message's own fields goes there: an address in `Cc` or `Bcc` gets the mail like one of `cc/3`
  or `bcc/3`, and a `Bcc` isn't shown to the others.
  """
  def header(%__MODULE__{} = m, name, value) do
    n = to_string(name)
    if not Regex.match?(~r/^[\x21-\x39\x3B-\x7E]+\z/, n), do: raise(ArgumentError, "Invalid mail header name: #{inspect(n)}")
    value = clean_header!(value)

    case String.downcase(n) do
      "to" -> Enum.reduce(addresses(value), m, fn {email, name}, m -> to(m, email, name) end)
      "cc" -> Enum.reduce(addresses(value), m, fn {email, name}, m -> cc(m, email, name) end)
      "bcc" -> Enum.reduce(addresses(value), m, fn {email, name}, m -> bcc(m, email, name) end)
      "from" -> Enum.reduce(addresses(value), m, fn {email, name}, m -> from(m, email, name) end)
      "reply-to" -> Enum.reduce(addresses(value), m, fn {email, name}, m -> reply_to(m, email, name) end)
      "subject" -> subject(m, value)
      _ -> %{m | headers: Map.put(m.headers, n, value)}
    end
  end

  # `Ann <ann@x.example>, "Doe, Bob" <bob@x.example>, cy@x.example`
  defp addresses(text) do
    for [one] <- Regex.scan(~r/(?:"(?:[^"\\]|\\.)*"|[^,"])+/, text), one = String.trim(one), one != "" do
      case Regex.run(~r/\A(.*)<([^<>]*)>\z/s, one) do
        [_, name, email] -> {email, name |> String.trim() |> unquoted()}
        nil -> {one, nil}
      end
    end
  end

  defp unquoted(name) do
    case Regex.run(~r/\A"(.*)"\z/s, name) do
      [_, inside] -> String.replace(inside, ~r/\\(.)/s, "\\1")
      nil -> name
    end
  end

  def attach(%__MODULE__{} = m, file_path, name \\ nil, mime \\ "application/octet-stream") do
    bytes = File.read!(file_path)
    attach_data(m, bytes, name || Path.basename(file_path), mime)
  end

  def attach_data(%__MODULE__{} = m, bytes, name, mime \\ "application/octet-stream") when is_binary(bytes) do
    clean_name = clean_header!(name) |> String.replace(["\"", "\\", "/"], "_")
    %{m | attachments: m.attachments ++ [%{name: clean_name, mime: clean_header!(mime), bytes: bytes}]}
  end

  def all_recipients(%__MODULE__{to: to, cc: cc, bcc: bcc}) do
    (to ++ cc ++ bcc) |> Enum.map(& &1.email) |> Enum.uniq()
  end

  def to_mime(%__MODULE__{} = m, host \\ "lyn.local") do
    if is_nil(m.from), do: raise(ArgumentError, "Mail message requires a From address")
    if all_recipients(m) == [], do: raise(ArgumentError, "Mail message requires at least one recipient")

    msg_id = "<#{:crypto.strong_rand_bytes(12) |> Base.encode16(case: :lower)}@#{clean_header!(host)}>"
    date = Calendar.strftime(DateTime.utc_now(), "%a, %d %b %Y %H:%M:%S +0000")

    hdrs = [
      "Message-ID: #{msg_id}",
      "Date: #{date}",
      "From: #{format_addr(m.from)}",
      "To: #{Enum.map_join(m.to, ", ", &format_addr/1)}",
      if(m.cc != [], do: "Cc: #{Enum.map_join(m.cc, ", ", &format_addr/1)}"),
      if(m.reply_to != nil, do: "Reply-To: #{format_addr(m.reply_to)}"),
      "Subject: #{encode_header_value(m.subject)}",
      "MIME-Version: 1.0"
    ]
    |> Enum.reject(&is_nil/1)

    extra_hdrs = Enum.map(m.headers, fn {k, v} -> "#{k}: #{v}" end)

    {ct_hdr, body} = build_mime_body(m)
    raw = Enum.join(hdrs ++ extra_hdrs ++ [ct_hdr, "", body], "\r\n")

    # What Studio lists, as people read it: those that aren't fields of the message
    shown =
      [{"Message-ID", msg_id}, {"Date", date}, {"MIME-Version", "1.0"}] ++
        Enum.sort(m.headers) ++ for(line <- String.split(ct_hdr, "\r\n"), [name, value] = String.split(line, ": ", parts: 2), do: {name, value})

    %{message_id: msg_id, raw: raw, headers: shown}
  end

  @doc false
  # An address as people read it
  def shown(nil), do: nil
  def shown(%{email: email, name: name}) when name in [nil, ""], do: email
  def shown(%{email: email, name: name}), do: "#{name} <#{email}>"

  def to_map(%__MODULE__{} = m) do
    %{
      "from" => m.from && %{"email" => m.from.email, "name" => m.from.name},
      "replyTo" => m.reply_to && %{"email" => m.reply_to.email, "name" => m.reply_to.name},
      "to" => Enum.map(m.to, &%{"email" => &1.email, "name" => &1.name}),
      "cc" => Enum.map(m.cc, &%{"email" => &1.email, "name" => &1.name}),
      "bcc" => Enum.map(m.bcc, &%{"email" => &1.email, "name" => &1.name}),
      "subject" => m.subject,
      "text" => m.text,
      "html" => m.html,
      "headers" => m.headers,
      "attachments" => Enum.map(m.attachments, &%{"name" => &1.name, "mime" => &1.mime, "b64" => Base.encode64(&1.bytes)})
    }
  end

  def from_map(map) when is_map(map) do
    m = make() |> subject(map["subject"] || "")
    m = if f = map["from"], do: from(m, f["email"], f["name"]), else: m
    m = if rt = map["replyTo"], do: reply_to(m, rt["email"], rt["name"]), else: m
    m = Enum.reduce(map["to"] || [], m, fn a, acc -> to(acc, a["email"], a["name"]) end)
    m = Enum.reduce(map["cc"] || [], m, fn a, acc -> cc(acc, a["email"], a["name"]) end)
    m = Enum.reduce(map["bcc"] || [], m, fn a, acc -> bcc(acc, a["email"], a["name"]) end)
    m = if map["text"], do: text(m, map["text"]), else: m
    m = if map["html"], do: html(m, map["html"]), else: m
    m = Enum.reduce(map["headers"] || %{}, m, fn {k, v}, acc -> header(acc, k, v) end)

    Enum.reduce(map["attachments"] || [], m, fn att, acc ->
      attach_data(acc, Base.decode64!(att["b64"]), att["name"], att["mime"])
    end)
  end

  def format_addr(%{email: email, name: nil}), do: email
  def format_addr(%{email: email, name: ""}), do: email
  def format_addr(%{email: email, name: name}), do: "#{encode_display_name(name)} <#{email}>"

  defp build_mime_body(m) do
    {content_ct, content_body} =
      cond do
        m.html != nil and m.text != nil ->
          b = "lyn_alt_" <> (:crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower))

          body =
            Enum.join(
              [
                "--#{b}",
                "Content-Type: text/plain; charset=utf-8",
                "Content-Transfer-Encoding: base64",
                "",
                chunk_b64(m.text),
                "--#{b}",
                "Content-Type: text/html; charset=utf-8",
                "Content-Transfer-Encoding: base64",
                "",
                chunk_b64(m.html),
                "--#{b}--"
              ],
              "\r\n"
            )

          {"Content-Type: multipart/alternative; boundary=\"#{b}\"", body}

        m.html != nil ->
          {"Content-Type: text/html; charset=utf-8\r\nContent-Transfer-Encoding: base64", chunk_b64(m.html)}

        true ->
          {"Content-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: base64", chunk_b64(m.text || "")}
      end

    if m.attachments == [] do
      {content_ct, content_body}
    else
      mb = "lyn_mix_" <> (:crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower))

      att_parts =
        Enum.map(m.attachments, fn a ->
          Enum.join(
            [
              "--#{mb}",
              "Content-Type: #{a.mime}; name=\"#{a.name}\"",
              "Content-Disposition: attachment; filename=\"#{a.name}\"",
              "Content-Transfer-Encoding: base64",
              "",
              chunk_b64(a.bytes)
            ],
            "\r\n"
          )
        end)

      mixed = Enum.join(["--#{mb}", content_ct, "", content_body] ++ att_parts ++ ["--#{mb}--"], "\r\n")
      {"Content-Type: multipart/mixed; boundary=\"#{mb}\"", mixed}
    end
  end

  defp chunk_b64(bin), do: bin |> Base.encode64() |> lines([]) |> IO.iodata_to_binary()

  defp lines(<<line::binary-size(76), rest::binary>>, done) when rest != "", do: lines(rest, [done, line, "\r\n"])
  defp lines(rest, done), do: [done, rest]

  defp addr!(email, name) do
    e = clean_header!(email) |> String.trim()

    if String.contains?(e, "\"") or
         not Regex.match?(~r/^[A-Za-z0-9.!#$%&'*+\/=?^_`{|}~-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+\z/, e) do
      raise ArgumentError, "Invalid email address: #{inspect(email)}"
    end

    n = if name != nil and name != "", do: clean_header!(name), else: nil
    %{email: e, name: n}
  end

  defp clean_header!(val) do
    s = to_string(val)

    if Regex.match?(~r/[\r\n\0]/, s) do
      raise ArgumentError, "Mail header value contains forbidden CR/LF/NUL characters"
    end

    s
  end

  defp encode_header_value(str) do
    if ascii_only?(str), do: str, else: encode_rfc2047(str)
  end

  defp encode_display_name(name) do
    cond do
      not ascii_only?(name) -> encode_rfc2047(name)
      Regex.match?(~r/^[A-Za-z0-9 !#$%&'*+\-\/=?^_`{|}~]+\z/, name) and not String.contains?(name, "=?") -> name
      true -> "\"" <> (name |> String.replace("\\", "\\\\") |> String.replace("\"", "\\\"")) <> "\""
    end
  end

  defp encode_rfc2047(str) do
    str
    |> String.graphemes()
    |> chunk_utf8_bytes(45, [], "")
    |> Enum.map_join(" ", fn chunk -> "=?UTF-8?B?#{Base.encode64(chunk)}?=" end)
  end

  defp chunk_utf8_bytes([], _max, acc, ""), do: Enum.reverse(acc)
  defp chunk_utf8_bytes([], _max, acc, cur), do: Enum.reverse([cur | acc])

  defp chunk_utf8_bytes([g | rest], max, acc, cur) do
    if byte_size(cur) + byte_size(g) > max and cur != "" do
      chunk_utf8_bytes(rest, max, [cur | acc], g)
    else
      chunk_utf8_bytes(rest, max, acc, cur <> g)
    end
  end

  defp ascii_only?(str), do: Regex.match?(~r/^[\x20-\x7E]*\z/, str)
end

defmodule Lyn.Mail.SmtpTransport do
  @moduledoc """
  Hardened zero-dependency SMTP transport (H-28):
  - Normalizes ALL CR, LF, CRLF -> CRLF and applies RFC 5321 dot-stuffing (prevents SMTP smuggling).
  - Requires STARTTLS for `encryption: :tls` (never silently downgrades) and verifies TLS certificates
    with `:ssl` + `Outbound.ssl_opts(host)`.
  - Refuses plaintext AUTH credentials unless explicitly configured with `encryption: :none`.
  """

  alias Lyn.Http.Outbound
  alias Lyn.Mail.Message

  defstruct host: "127.0.0.1",
            port: 587,
            username: nil,
            password: nil,
            encryption: :tls,
            helo_host: "lyn.local",
            timeout: 10_000

  def new(opts \\ []) do
    enc = Keyword.get(opts, :encryption, :tls)

    if enc not in [:tls, :ssl, :none] do
      raise ArgumentError, "SMTP encryption must be :tls, :ssl, or :none, got #{inspect(enc)}"
    end

    %__MODULE__{
      host: Keyword.get(opts, :host, "127.0.0.1"),
      port: Keyword.get(opts, :port, 587),
      username: Keyword.get(opts, :username),
      password: Keyword.get(opts, :password),
      encryption: enc,
      helo_host: Keyword.get(opts, :helo_host, "lyn.local"),
      timeout: trunc(Keyword.get(opts, :timeout, 10.0) * 1000)
    }
  end

  @doc "H-28: Normalizes bare CR, bare LF, and CRLF into CRLF and dot-stuffs leading periods."
  def data_section(raw) when is_binary(raw) do
    normalized =
      raw
      |> String.replace("\r\n", "\n")
      |> String.replace("\r", "\n")
      |> String.split("\n")
      |> Enum.map_join("\r\n", fn line ->
        if String.starts_with?(line, "."), do: "." <> line, else: line
      end)

    trimmed = if String.ends_with?(normalized, "\r\n"), do: normalized, else: normalized <> "\r\n"
    trimmed <> ".\r\n"
  end

  def send(%__MODULE__{} = t, %Message{} = msg), do: send(t, msg, Message.to_mime(msg, t.helo_host))

  @doc false
  # ...with what `Message.to_mime/2` made of it
  def send(%__MODULE__{} = t, %Message{} = msg, %{message_id: msg_id, raw: raw}) do
    {mod, sock} = open_socket!(t)

    try do
      expect_code!(mod, sock, t.timeout, [220])
      ehlo_lines = cmd!(mod, sock, t.timeout, "EHLO #{t.helo_host}", [250])

      {mod, sock, encrypted?, ehlo_lines} =
        if t.encryption == :tls do
          exts = parse_ehlo_exts(ehlo_lines)

          if not MapSet.member?(exts, "STARTTLS") do
            raise RuntimeError, "SMTP server does not advertise STARTTLS (downgrade refused)"
          end

          _ = cmd!(mod, sock, t.timeout, "STARTTLS", [220])
          :ssl.start()

          case :ssl.connect(sock, Outbound.ssl_opts(t.host), t.timeout) do
            {:ok, tls_sock} ->
              lines2 = cmd!(:ssl, tls_sock, t.timeout, "EHLO #{t.helo_host}", [250])
              {:ssl, tls_sock, true, lines2}

            {:error, reason} ->
              raise RuntimeError, "SMTP STARTTLS handshake failed: #{inspect(reason)}"
          end
        else
          {mod, sock, t.encryption == :ssl, ehlo_lines}
        end

      if t.username != nil and t.username != "" do
        if not encrypted? and t.encryption != :none do
          raise RuntimeError, "Refusing to send SMTP AUTH credentials over plaintext connection"
        end

        exts = parse_ehlo_exts(ehlo_lines)

        if MapSet.member?(exts, "AUTH PLAIN") or Enum.any?(ehlo_lines, &String.contains?(String.upcase(&1), "PLAIN")) do
          token = Base.encode64("\0#{t.username}\0#{t.password || ""}")
          _ = cmd!(mod, sock, t.timeout, "AUTH PLAIN #{token}", [235])
        else
          _ = cmd!(mod, sock, t.timeout, "AUTH LOGIN", [334])
          _ = cmd!(mod, sock, t.timeout, Base.encode64(t.username), [334])
          _ = cmd!(mod, sock, t.timeout, Base.encode64(t.password || ""), [235])
        end
      end

      _ = cmd!(mod, sock, t.timeout, "MAIL FROM:<#{msg.from.email}>", [250])

      Enum.each(Message.all_recipients(msg), fn rcpt ->
        _ = cmd!(mod, sock, t.timeout, "RCPT TO:<#{rcpt}>", [250, 251])
      end)

      _ = cmd!(mod, sock, t.timeout, "DATA", [354])
      :ok = mod.send(sock, data_section(raw))
      _ = expect_code!(mod, sock, t.timeout, [250])
      _ = mod.send(sock, "QUIT\r\n")
      msg_id
    after
      mod.close(sock)
    end
  end

  defp open_socket!(%__MODULE__{encryption: :ssl, host: host, port: port, timeout: timeout}) do
    :ssl.start()

    case :ssl.connect(String.to_charlist(host), port, [:binary, {:packet, :line}, {:active, false}] ++ Outbound.ssl_opts(host), timeout) do
      {:ok, sock} -> {:ssl, sock}
      {:error, reason} -> raise RuntimeError, "SMTPS connect failed: #{inspect(reason)}"
    end
  end

  defp open_socket!(%__MODULE__{host: host, port: port, timeout: timeout}) do
    case :gen_tcp.connect(String.to_charlist(host), port, [:binary, {:packet, :line}, {:active, false}], timeout) do
      {:ok, sock} -> {:gen_tcp, sock}
      {:error, reason} -> raise RuntimeError, "SMTP connect failed: #{inspect(reason)}"
    end
  end

  defp cmd!(mod, sock, timeout, line, ok_codes) do
    :ok = mod.send(sock, line <> "\r\n")
    expect_code!(mod, sock, timeout, ok_codes)
  end

  defp expect_code!(mod, sock, timeout, ok_codes) do
    lines = read_reply(mod, sock, timeout, [])
    last = List.last(lines) || ""

    case Integer.parse(String.slice(last, 0, 3)) do
      {code, ""} ->
        if code in ok_codes, do: lines, else: raise(RuntimeError, "SMTP unexpected reply (#{code}): #{last}")

      _ ->
        raise RuntimeError, "SMTP malformed reply: #{last}"
    end
  end

  defp read_reply(mod, sock, timeout, acc) do
    case mod.recv(sock, 0, timeout) do
      {:ok, line} ->
        trimmed = String.trim_trailing(line, "\r\n")
        acc2 = acc ++ [trimmed]
        if byte_size(trimmed) >= 4 and binary_part(trimmed, 3, 1) == "-", do: read_reply(mod, sock, timeout, acc2), else: acc2

      {:error, reason} ->
        raise RuntimeError, "SMTP read error: #{inspect(reason)}"
    end
  end

  defp parse_ehlo_exts(lines) do
    lines
    |> Enum.drop(1)
    |> Enum.map(fn l -> l |> String.slice(4..-1//1) |> String.trim() |> String.upcase() end)
    |> MapSet.new()
  end
end

defmodule Lyn.Mail.Mailer do
  @moduledoc """
  Full-stack Mailer supporting SMTP, Resend/Postmark/Mailgun HTTP APIs (via `Outbound`),
  `0600`/`0700` LogTransport (H-30), ArrayTransport (`Mailer.fake/0`), `.lynx` component emails,
  and queued delivery via `Lyn.Queue`.
  """

  alias Lyn.Config.Env
  alias Lyn.Dev.Activity
  alias Lyn.Http.Outbound
  alias Lyn.Mail.{Message, SmtpTransport}
  alias Lyn.Queue
  alias Lyn.State

  @ns :mailer
  @queue_handler "_lyn_mail_send"

  def configure(opts \\ []) do
    Enum.each(opts, fn {k, v} -> State.put_global(@ns, k, v) end)
    :ok
  end

  def use_smtp(opts), do: State.put_global(@ns, :transport, {:smtp, SmtpTransport.new(opts)})

  def use_resend(api_key, opts \\ []) do
    State.put_global(@ns, :transport, {:http_api, %{provider: :resend, api_key: api_key, sender: Keyword.get(opts, :sender)}})
  end

  def use_postmark(token, opts \\ []) do
    State.put_global(@ns, :transport, {:http_api, %{provider: :postmark, api_key: token, sender: Keyword.get(opts, :sender)}})
  end

  def use_mailgun(api_key, domain, opts \\ []) do
    base = Keyword.get(opts, :base_url, "https://api.mailgun.net/v3")
    State.put_global(@ns, :transport, {:http_api, %{provider: :mailgun, api_key: api_key, domain: domain, base_url: base, sender: Keyword.get(opts, :sender)}})
  end

  def use_log(log_file \\ nil, opts \\ []) do
    State.put_global(@ns, :transport, {:log, %{file: log_file, summary_only: Keyword.get(opts, :summary_only, false)}})
  end

  def fake(default_from_email \\ "noreply@lyn.local", default_from_name \\ "Lyn") do
    State.put_global(@ns, :default_from, {default_from_email, default_from_name})
    State.put_global(@ns, :sent, [])
    State.put_global(@ns, :transport, :array)
    :ok
  end

  @doc """
  Hands a message to the transport and gives its id. In development Lyn Studio keeps a note of it (see `Lyn.Dev.Activity`),
  also when it fails. That never changes what happens to the mail.
  """
  def send(%Message{} = msg) do
    msg = apply_default_from(msg)
    transport = State.get_global(@ns, :transport) || default_transport()
    # (a message without a sender or a recipient is refused here, before any transport had it)
    built = Message.to_mime(msg, with({:smtp, smtp} <- transport, do: smtp.helo_host, else: (_ -> "lyn.local")))

    try do
      id = deliver(transport, msg, built)
      note(transport, msg, built, if(match?({:log, _}, transport), do: :logged, else: :sent), nil)
      id
    rescue
      e ->
        note(transport, msg, built, :failed, Exception.message(e))
        reraise e, __STACKTRACE__
    catch
      kind, reason ->
        note(transport, msg, built, :failed, inspect(reason, limit: 20))
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  defp default_transport do
    if Env.is_production?() do
      :none
    else
      env_name = String.downcase(to_string(Env.raw("APP_ENV") || "local"))
      {:log, %{file: nil, summary_only: not (env_name in ["local", "dev", "development", "testing", "test"])}}
    end
  end

  # (`fake/2` is for tests: nobody looks for those)
  defp note(:array, _, _, _, _), do: :ok

  defp note(transport, msg, built, status, error) do
    Activity.add_mail(%{
      from: Message.shown(msg.from),
      reply_to: Message.shown(msg.reply_to),
      to: Enum.map(msg.to, &Message.shown/1),
      cc: Enum.map(msg.cc, &Message.shown/1),
      bcc: Enum.map(msg.bcc, &Message.shown/1),
      subject: msg.subject,
      text: msg.text,
      html: msg.html,
      # (an API builds the message itself: these are what the app gave it)
      headers: if(match?({:http_api, _}, transport), do: Enum.sort(msg.headers), else: built.headers),
      attachments: msg.attachments,
      transport: transport_name(transport),
      status: status,
      error: error
    })
  end

  defp transport_name({:http_api, %{provider: provider}}), do: provider
  defp transport_name({name, _}), do: name
  defp transport_name(name), do: name

  @doc false
  # The passwords and keys of the transport: Studio takes them out of the messages it shows
  def secrets do
    case State.get_global(@ns, :transport) do
      {:smtp, %{password: password}} when is_binary(password) -> [password, Base.encode64(password)]
      {:http_api, %{api_key: key}} when is_binary(key) -> [key]
      _ -> []
    end
  end

  def queue(%Message{} = msg, opts \\ []) do
    msg = apply_default_from(msg)
    Queue.dispatch(@queue_handler, Message.to_map(msg), Keyword.put_new(opts, :queue, "mail"))
  end

  def sent, do: State.get_global(@ns, :sent, [])

  def assert_sent(predicate \\ nil) do
    msgs = sent()

    found =
      if is_function(predicate, 1) do
        Enum.find(msgs, predicate)
      else
        List.first(msgs)
      end

    found || raise(RuntimeError, "Expected matching email to have been sent, found #{length(msgs)} message(s)")
  end

  def reset do
    State.clear_global(@ns)
    :ok
  end

  @doc false
  # What every worker does with a job of `queue/2`, see Lyn.Queue
  def deliver_queued(payload, job) do
    Queue.Job.progress(job, 30, "Sending email")
    id = send(Message.from_map(payload))
    Queue.Job.progress(job, 100, "Delivered", %{"messageId" => id})
    %{"messageId" => id}
  end

  defp apply_default_from(%Message{from: nil} = msg) do
    case State.get_global(@ns, :default_from) do
      {email, name} -> Message.from(msg, email, name)
      nil -> msg
    end
  end

  defp apply_default_from(msg), do: msg

  defp deliver(:none, _msg, _built), do: raise(RuntimeError, "No mail transport configured in production")

  defp deliver(:array, msg, %{message_id: mid}) do
    State.put_global(@ns, :sent, sent() ++ [msg])
    mid
  end

  defp deliver({:log, %{file: log_file, summary_only: summary?}}, msg, %{message_id: mid, raw: raw}) do
    entry =
      if summary? do
        "[lyn-mail] #{mid} to=#{Enum.join(Message.all_recipients(msg), ",")} subject=#{msg.subject}\n"
      else
        "=== LYN MAIL #{mid} ===\n#{raw}\n\n"
      end

    if is_binary(log_file) and log_file != "" do
      dir = Path.dirname(log_file)
      File.mkdir_p!(dir)
      _ = File.chmod(dir, 0o700)
      File.write!(log_file, entry, [:append])
      _ = File.chmod(log_file, 0o600)
    end

    mid
  end

  defp deliver({:smtp, smtp}, msg, built), do: SmtpTransport.send(smtp, msg, built)

  defp deliver({:http_api, %{provider: :resend, api_key: key, sender: sender}}, msg, _built) do
    payload =
      %{
        "from" => Message.format_addr(msg.from),
        "to" => Enum.map(msg.to, &Message.format_addr/1),
        "subject" => msg.subject
      }
      |> put_if("cc", msg.cc != [], Enum.map(msg.cc, &Message.format_addr/1))
      |> put_if("bcc", msg.bcc != [], Enum.map(msg.bcc, &Message.format_addr/1))
      |> put_if("reply_to", msg.reply_to != nil, msg.reply_to && Message.format_addr(msg.reply_to))
      |> put_if("html", msg.html != nil, msg.html)
      |> put_if("text", msg.text != nil, msg.text)
      |> put_if("headers", msg.headers != %{}, msg.headers)
      |> put_if("attachments", msg.attachments != [], Enum.map(msg.attachments, &%{"filename" => &1.name, "content_type" => &1.mime, "content" => Base.encode64(&1.bytes)}))

    res =
      Outbound.request(:post, "https://api.resend.com/emails",
        headers: [{"Authorization", "Bearer #{key}"}, {"Content-Type", "application/json"}],
        body: JSON.encode!(payload),
        sender: sender
      )

    extract_api_id!(res, "Resend")
  end

  defp deliver({:http_api, %{provider: :postmark, api_key: key, sender: sender}}, msg, _built) do
    payload =
      %{
        "From" => Message.format_addr(msg.from),
        "To" => Enum.map_join(msg.to, ", ", &Message.format_addr/1),
        "Subject" => msg.subject
      }
      |> put_if("Cc", msg.cc != [], Enum.map_join(msg.cc, ", ", &Message.format_addr/1))
      |> put_if("Bcc", msg.bcc != [], Enum.map_join(msg.bcc, ", ", &Message.format_addr/1))
      |> put_if("ReplyTo", msg.reply_to != nil, msg.reply_to && Message.format_addr(msg.reply_to))
      |> put_if("HtmlBody", msg.html != nil, msg.html)
      |> put_if("TextBody", msg.text != nil, msg.text)
      |> put_if("Headers", msg.headers != %{}, for({name, value} <- Enum.sort(msg.headers), do: %{"Name" => name, "Value" => value}))
      |> put_if("Attachments", msg.attachments != [], Enum.map(msg.attachments, &%{"Name" => &1.name, "ContentType" => &1.mime, "Content" => Base.encode64(&1.bytes)}))

    res =
      Outbound.request(:post, "https://api.postmarkapp.com/email",
        headers: [{"X-Postmark-Server-Token", key}, {"Content-Type", "application/json"}],
        body: JSON.encode!(payload),
        sender: sender
      )

    extract_api_id!(res, "Postmark")
  end

  defp deliver({:http_api, %{provider: :mailgun, api_key: key, domain: domain, base_url: base, sender: sender}}, msg, _built) do
    auth = "Basic " <> Base.encode64("api:#{key}")

    form =
      %{
        "from" => Message.format_addr(msg.from),
        "to" => Enum.map_join(msg.to, ", ", &Message.format_addr/1),
        "subject" => msg.subject
      }
      |> put_if("cc", msg.cc != [], Enum.map_join(msg.cc, ", ", &Message.format_addr/1))
      |> put_if("bcc", msg.bcc != [], Enum.map_join(msg.bcc, ", ", &Message.format_addr/1))
      |> put_if("h:Reply-To", msg.reply_to != nil, msg.reply_to && Message.format_addr(msg.reply_to))
      |> put_if("html", msg.html != nil, msg.html)
      |> put_if("text", msg.text != nil, msg.text)
      |> Map.merge(Map.new(msg.headers, fn {name, value} -> {"h:" <> name, value} end))

    {type, body} = if msg.attachments == [], do: {"application/x-www-form-urlencoded", URI.encode_query(form)}, else: multipart(form, msg.attachments)

    res =
      Outbound.request(:post, "#{String.trim_trailing(base, "/")}/#{domain}/messages",
        headers: [{"Authorization", auth}, {"Content-Type", type}],
        body: body,
        sender: sender
      )

    extract_api_id!(res, "Mailgun")
  end

  defp multipart(form, attachments) do
    boundary = "lyn_form_" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)
    fields = for {name, value} <- form, do: ["--", boundary, "\r\nContent-Disposition: form-data; name=\"", String.replace(name, "\"", "%22"), "\"\r\n\r\n", value, "\r\n"]

    files =
      for file <- attachments do
        ["--", boundary, "\r\nContent-Disposition: form-data; name=\"attachment\"; filename=\"", file.name, "\"\r\nContent-Type: ", file.mime, "\r\n\r\n", file.bytes, "\r\n"]
      end

    {"multipart/form-data; boundary=" <> boundary, IO.iodata_to_binary([fields, files, "--", boundary, "--\r\n"])}
  end

  defp extract_api_id!({:ok, %{status: s, body: body}}, provider) when s in 200..299 do
    case JSON.decode(body) do
      {:ok, %{"id" => id}} -> to_string(id)
      {:ok, %{"MessageID" => id}} -> to_string(id)
      _ -> "#{String.downcase(provider)}-#{:crypto.strong_rand_bytes(6) |> Base.encode16(case: :lower)}"
    end
  end

  defp extract_api_id!({:ok, %{status: s}}, provider), do: raise(RuntimeError, "#{provider} API failed with HTTP #{s}")
  defp extract_api_id!({:error, r}, provider), do: raise(RuntimeError, "#{provider} API error: #{inspect(r)}")

  defp put_if(map, _k, false, _v), do: map
  defp put_if(map, k, true, v), do: Map.put(map, k, v)
end
