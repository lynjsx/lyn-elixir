defmodule Lyn.Http.UploadedFile do
  @moduledoc """
  Hardened multipart uploaded file value object (H-29):
  - Server-side content sniffing (magic bytes) rather than trusting client MIME or filename.
  - Filename sanitization (`safe_name/1`: no path separators, NUL, controls, leading dots; <= 200 bytes).
  - Blocks 52+ dangerous executable/page extensions and excludes `image/svg+xml` from `image/*` wildcards.
  """

  alias Lyn.Storage
  alias Lyn.Validation.ValidationError

  @mime_extensions %{
    "image/png" => ["png"],
    "image/jpeg" => ["jpg", "jpeg"],
    "image/gif" => ["gif"],
    "image/webp" => ["webp"],
    "image/avif" => ["avif"],
    "image/bmp" => ["bmp"],
    "image/x-icon" => ["ico"],
    "application/pdf" => ["pdf"],
    "application/zip" => ["zip"],
    "application/gzip" => ["gz"],
    "application/json" => ["json"],
    "text/plain" => ["txt", "log"],
    "text/csv" => ["csv"],
    "text/markdown" => ["md"],
    "audio/mpeg" => ["mp3"],
    "audio/wav" => ["wav"],
    "audio/ogg" => ["ogg"],
    "video/mp4" => ["mp4"],
    "video/webm" => ["webm"],
    "font/woff" => ["woff"],
    "font/woff2" => ["woff2"],
    "application/octet-stream" => ["bin"]
  }

  @dangerous_extensions MapSet.new(~w(
    php phtml phar pht phps php3 php4 php5 php6 php7 php8 inc
    htaccess htpasswd ini shtml shtm stm cgi pl py rb sh
    asp aspx ashx asmx cer jsp jspx cfm
    html htm xhtml xht mht mhtml svg svgz xml xsl xslt
    js mjs swf hta exe dll bat cmd com ex exs eex heex lynx lex
  ))

  defstruct name: "upload.bin",
            tmp_path: nil,
            mime_type: "application/octet-stream",
            size: 0,
            error: 0,
            raw_bytes: nil

  def from_bytes(name, contents, declared_mime \\ "application/octet-stream") when is_binary(contents) do
    sniffed = sniff_mime(contents, declared_mime)

    %__MODULE__{
      name: safe_name(name),
      tmp_path: nil,
      mime_type: sniffed,
      size: byte_size(contents),
      error: 0,
      raw_bytes: contents
    }
  end

  def fake(name, contents, mime_type \\ "application/octet-stream") when is_binary(contents) do
    %__MODULE__{
      name: safe_name(name),
      tmp_path: nil,
      mime_type: mime_type,
      size: byte_size(contents),
      error: 0,
      raw_bytes: contents
    }
  end

  @doc "H-29: Sanitizes client filename — strips directories, controls, leading dots/spaces, max 200 bytes."
  def safe_name(name) when is_binary(name) do
    base =
      name
      |> String.split(~r/[\/\\]/)
      |> List.last()
      |> Kernel.||("")
      |> String.replace(~r/[\x00-\x1F\x7F]+/, "")
      |> String.trim()
      |> String.trim_leading(".")
      |> String.trim()
      |> String.trim_leading(".")

    trimmed = truncate_utf8_bytes(base, 200)
    if trimmed == "", do: "upload.bin", else: trimmed
  end

  def safe_name(_), do: "upload.bin"

  def valid?(%__MODULE__{error: 0}), do: true
  def valid?(_), do: false

  def extension(%__MODULE__{name: name}) do
    case Path.extname(name) do
      "." <> ext -> String.downcase(ext)
      _ -> ""
    end
  end

  def contents(%__MODULE__{raw_bytes: bytes}) when is_binary(bytes), do: bytes
  def contents(%__MODULE__{tmp_path: path}) when is_binary(path), do: File.read!(path)
  def contents(_), do: ""

  def hash(%__MODULE__{} = f, algo \\ :sha256) do
    :crypto.hash(algo, contents(f)) |> Base.encode16(case: :lower)
  end

  def validate!(%__MODULE__{} = f, opts \\ []) do
    max_bytes = Keyword.get(opts, :max_bytes, 10_485_760)
    allowed_mimes = Keyword.get(opts, :allowed_mimes, [])
    allowed_exts = Keyword.get(opts, :allowed_extensions, [])
    field = Keyword.get(opts, :field, "file") |> to_string()

    cond do
      not valid?(f) ->
        raise ValidationError, errors: %{field => ["File upload failed."]}

      max_bytes > 0 and f.size > max_bytes ->
        raise ValidationError, errors: %{field => ["The #{field} exceeds maximum allowed size of #{max_bytes} bytes."]}

      allowed_mimes != [] and not mime_allowed?(f.mime_type, allowed_mimes) ->
        raise ValidationError, errors: %{field => ["The #{field} MIME type '#{f.mime_type}' is not allowed."]}

      allowed_exts != [] and not (extension(f) in Enum.map(allowed_exts, &(String.downcase(to_string(&1)) |> String.trim_leading(".")))) ->
        raise ValidationError, errors: %{field => ["The #{field} file extension is not allowed."]}

      true ->
        f
    end
  end

  defp mime_allowed?(mime, allowed) do
    m = String.downcase(String.trim(mime))

    Enum.any?(allowed, fn pat ->
      p = String.downcase(String.trim(to_string(pat)))

      cond do
        p == m ->
          true

        String.ends_with?(p, "/*") ->
          # Explicitly exclude image/svg+xml from wildcard matching (H-29)
          if m == "image/svg+xml" do
            false
          else
            prefix = String.slice(p, 0..-2//1)
            String.starts_with?(m, prefix)
          end

        true ->
          false
      end
    end)
  end

  def safe_extension(%__MODULE__{mime_type: mime} = f) do
    client_ext = extension(f)

    case Map.get(@mime_extensions, String.downcase(mime)) do
      [canonical | _] = aliases ->
        if client_ext in aliases and not dangerous_extension?(client_ext), do: client_ext, else: canonical

      nil ->
        cond do
          client_ext == "" -> "bin"
          dangerous_extension?(client_ext) -> "bin"
          Regex.match?(~r/^[a-z0-9]{1,10}\z/, client_ext) -> client_ext
          true -> "bin"
        end
    end
  end

  def dangerous_extension?(ext) when is_binary(ext) do
    low = String.downcase(String.trim_leading(ext, "."))
    MapSet.member?(@dangerous_extensions, low) or Regex.match?(~r/^(?:php\d*|pht.*|phar)\z/, low)
  end

  def store(%__MODULE__{} = f, directory \\ "uploads", disk \\ nil) do
    rand = :crypto.strong_rand_bytes(12) |> Base.encode16(case: :lower)
    ext = safe_extension(f)
    dir = String.trim(directory, "/")
    path = if dir == "", do: "#{rand}.#{ext}", else: "#{dir}/#{rand}.#{ext}"
    store_as(f, path, disk)
    path
  end

  def store_as(%__MODULE__{} = f, path, disk \\ nil) do
    Storage.put(path, contents(f), %{"Content-Type" => f.mime_type}, disk)
    path
  end

  def move_to(%__MODULE__{} = f, dest) do
    File.mkdir_p!(Path.dirname(dest))
    File.write!(dest, contents(f))
    :ok
  end

  def to_map(%__MODULE__{} = f) do
    %{"name" => f.name, "mimeType" => f.mime_type, "size" => f.size, "extension" => extension(f)}
  end

  @doc "Server-side content sniffing via magic bytes (H-29)."
  def sniff_mime(bytes, fallback \\ "application/octet-stream") when is_binary(bytes) do
    cond do
      byte_size(bytes) >= 8 and binary_part(bytes, 0, 8) == <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A>> ->
        "image/png"

      byte_size(bytes) >= 3 and binary_part(bytes, 0, 3) == <<0xFF, 0xD8, 0xFF>> ->
        "image/jpeg"

      byte_size(bytes) >= 6 and binary_part(bytes, 0, 6) in ["GIF87a", "GIF89a"] ->
        "image/gif"

      byte_size(bytes) >= 12 and binary_part(bytes, 0, 4) == "RIFF" and binary_part(bytes, 8, 4) == "WEBP" ->
        "image/webp"

      byte_size(bytes) >= 5 and binary_part(bytes, 0, 5) == "%PDF-" ->
        "application/pdf"

      byte_size(bytes) >= 4 and binary_part(bytes, 0, 4) == <<"PK", 3, 4>> ->
        "application/zip"

      byte_size(bytes) >= 2 and binary_part(bytes, 0, 2) == <<0x1F, 0x8B>> ->
        "application/gzip"

      byte_size(bytes) >= 8 and binary_part(bytes, 4, 4) == "ftyp" ->
        "video/mp4"

      byte_size(bytes) >= 3 and binary_part(bytes, 0, 3) == "ID3" ->
        "audio/mpeg"

      looks_like_svg?(bytes) ->
        "image/svg+xml"

      looks_like_html?(bytes) ->
        "text/html"

      String.valid?(bytes) and not String.contains?(bytes, <<0>>) ->
        trimmed = String.trim_leading(bytes)

        cond do
          fallback in ["text/csv", "application/json", "text/markdown", "text/plain"] ->
            fallback

          String.starts_with?(trimmed, ["{", "["]) and match?({:ok, _}, JSON.decode(trimmed)) ->
            "application/json"

          true ->
            "text/plain"
        end

      true ->
        "application/octet-stream"
    end
  end

  defp looks_like_svg?(bytes) do
    head = binary_part(bytes, 0, min(512, byte_size(bytes)))
    String.valid?(head) and Regex.match?(~r/<svg\b/i, head)
  end

  defp looks_like_html?(bytes) do
    head = binary_part(bytes, 0, min(512, byte_size(bytes)))
    String.valid?(head) and Regex.match?(~r/^\s*(?:<!doctype\s+html|<html\b|<script\b)/i, head)
  end

  defp truncate_utf8_bytes(str, max_bytes) when byte_size(str) <= max_bytes, do: str

  defp truncate_utf8_bytes(str, max_bytes) do
    str
    |> String.graphemes()
    |> Enum.reduce_while("", fn g, acc ->
      if byte_size(acc) + byte_size(g) <= max_bytes, do: {:cont, acc <> g}, else: {:halt, acc}
    end)
  end
end
