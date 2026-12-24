defmodule Lyn.UploadedFileTest do
  @moduledoc "Files that visitors send: their real type, a name that harms nothing, and where they are kept."
  use ExUnit.Case, async: false

  alias Lyn.Http.{Request, UploadedFile}
  alias Lyn.Storage
  alias Lyn.Test.DevApp
  alias Lyn.Validation.ValidationError

  @png <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, 1, 2>>

  test "the type comes from the content" do
    for {bytes, type} <- [
          {@png, "image/png"}, {<<0xFF, 0xD8, 0xFF, 0>>, "image/jpeg"}, {"GIF89a..", "image/gif"}, {"RIFF1234WEBPVP8", "image/webp"}, {"%PDF-1.7", "application/pdf"},
          {<<"PK", 3, 4, 0>>, "application/zip"}, {<<0x1F, 0x8B, 8>>, "application/gzip"}, {<<0, 0, 0, 24, "ftypisom">>, "video/mp4"}, {"ID3x", "audio/mpeg"},
          {"<?xml version=\"1.0\"?><svg onload=\"x\">", "image/svg+xml"}, {" <!DOCTYPE html><p>", "text/html"}, {"<script>x</script>", "text/html"},
          {" {\"a\":1}", "application/json"}, {"{not json", "text/plain"}, {"words", "text/plain"}, {<<0, 1, 2>>, "application/octet-stream"}, {<<255, 254>>, "application/octet-stream"}
        ] do
      assert {bytes, type} == {bytes, UploadedFile.sniff_mime(bytes, "image/png")}
    end

    # What a text holds only the sender knows
    assert UploadedFile.sniff_mime("a,b", "text/csv") == "text/csv"
    assert UploadedFile.from_bytes("a.png", "<script>", "image/png").mime_type == "text/html"
    assert UploadedFile.fake("a.png", "x", "image/png").mime_type == "image/png"
  end

  test "a name has no folders, control characters or dots in front, and isn't endless" do
    for {name, safe} <- [
          {"../../etc/passwd", "passwd"}, {"C:\\Users\\a\\b.txt", "b.txt"}, {".htaccess", "htaccess"}, {" .. .x", "x"}, {"a\0b\n.txt", "ab.txt"}, {"", "upload.bin"}, {"...", "upload.bin"},
          {"a/", "upload.bin"}, {nil, "upload.bin"}, {"žluť.txt", "žluť.txt"}
        ] do
      assert {name, safe} == {name, UploadedFile.safe_name(name)}
    end

    long = UploadedFile.safe_name(String.duplicate("ž", 150))
    assert long == String.duplicate("ž", 100)
  end

  test "a stored file gets an ending that a web server doesn't run" do
    for {name, type, ending} <- [
          {"a.png", "image/png", "png"}, {"a.JPEG", "image/jpeg", "jpeg"}, {"a.php", "image/png", "png"}, {"a.log", "text/plain", "log"}, {"a.html", "text/html", "bin"},
          {"a.phtml7", "application/x-php", "bin"}, {"a.svg", "image/svg+xml", "bin"}, {"a", "application/x-odd", "bin"}, {"a.dwg", "application/x-odd", "dwg"}, {"a.d-g", "application/x-odd", "bin"},
          {"a.exs", "application/x-odd", "bin"}, {"a.lynx", "application/x-odd", "bin"}, {"a.lex", "application/x-odd", "bin"}
        ] do
      assert {name, type, ending} == {name, type, UploadedFile.safe_extension(UploadedFile.fake(name, "x", type))}
    end

    assert UploadedFile.dangerous_extension?(".PHP5") and UploadedFile.dangerous_extension?("pht") and not UploadedFile.dangerous_extension?("txt")
  end

  test "rules for a file" do
    file = UploadedFile.fake("a.PNG", "12345", "image/png")
    why = fn file, opts -> try(do: UploadedFile.validate!(file, opts), rescue: (e in ValidationError -> e.errors)) end
    assert why.(file, allowed_mimes: ["image/*"], allowed_extensions: [".png"], max_bytes: 5) == file
    assert why.(file, allowed_mimes: ["image/png"]) == file
    assert why.(file, max_bytes: 0) == file
    assert why.(file, max_bytes: 4, field: :photo) == %{"photo" => ["The photo exceeds maximum allowed size of 4 bytes."]}
    assert why.(file, allowed_mimes: ["application/pdf", "text/*"]) == %{"file" => ["The file MIME type 'image/png' is not allowed."]}
    assert why.(file, allowed_extensions: ["jpg"]) == %{"file" => ["The file file extension is not allowed."]}
    assert why.(%{file | error: 1}, []) == %{"file" => ["File upload failed."]}
    # A drawing can hold a script: `image/*` doesn't mean it
    svg = UploadedFile.fake("a.svg", "<svg/>", "image/svg+xml")
    assert %{"file" => [_]} = why.(svg, allowed_mimes: ["image/*"])
    assert why.(svg, allowed_mimes: ["image/svg+xml"]) == svg
  end

  test "is read, stored and moved" do
    DevApp.reset()
    on_exit(&DevApp.reset/0)
    dir = DevApp.folder()
    Storage.fake()
    file = UploadedFile.from_bytes("notes.txt", "hello")

    assert "avatars/" <> name = path = UploadedFile.store(file, "/avatars/")
    assert name =~ ~r/\A[0-9a-f]{24}\.txt\z/
    assert Storage.get(path) == "hello"
    assert UploadedFile.store(file, "") =~ ~r/\A[0-9a-f]{24}\.txt\z/
    assert UploadedFile.store_as(file, "x/mine.txt") == "x/mine.txt"
    assert Storage.get("x/mine.txt") == "hello"

    target = Path.join(dir, "new/folder/notes.txt")
    assert UploadedFile.move_to(file, target) == :ok
    assert File.read!(target) == "hello"
    on_disk = %UploadedFile{name: "notes.txt", tmp_path: target}
    assert UploadedFile.contents(on_disk) == "hello"
    assert UploadedFile.contents(%UploadedFile{}) == ""
    assert UploadedFile.hash(on_disk) == Base.encode16(:crypto.hash(:sha256, "hello"), case: :lower)
    assert UploadedFile.hash(on_disk, :md5) == "5d41402abc4b2a76b9719d911017c592"
    assert UploadedFile.to_map(file) == %{"name" => "notes.txt", "mimeType" => "text/plain", "size" => 5, "extension" => "txt"}
    assert UploadedFile.valid?(file) and not UploadedFile.valid?(nil)
  end

  defp multipart(parts, line \\ "\r\n") do
    body = Enum.map_join(parts, fn {head, content} -> "--XX#{line}#{head}#{line}#{line}#{content}#{line}" end) <> "--XX--#{line}"
    Request.new(method: "POST", headers: %{"Content-Type" => "multipart/form-data; boundary=XX"}, body: body)
  end

  test "a form with files comes in whole, line breaks at the end of a file included" do
    for line <- ["\r\n", "\n"] do
      csv = "a,b#{line}1,2#{line}#{line}"

      request =
        multipart(
          [
            {~s(Content-Disposition: form-data; name="title"), "Hi#{line}"},
            {~s(Content-Disposition: form-data; name="tags[]"), "a"},
            {~s(Content-Disposition: form-data; name="tags[]"), "b"},
            {~s(content-disposition: form-data; name="doc"; filename="../rows.csv"#{line}Content-Type: text/csv), csv},
            {~s(Content-Disposition: form-data; name="pics[]"; filename="a.png"#{line}Content-Type: text/plain), @png},
            {~s(Content-Disposition: form-data; name="pics[]"; filename=""), "x"},
            {~s(Content-Disposition: form-data; name="none"; filename=""), ""},
            {"X-Odd: 1#{line}no colon", "dropped"}
          ],
          line
        )

      assert request.form == %{"title" => "Hi#{line}", "tags" => ["a", "b"]}
      assert UploadedFile.contents(Request.file(request, :doc)) == csv
      assert %{name: "rows.csv", mime_type: "text/csv"} = Request.file(request, "doc")
      assert [%{name: "a.png", mime_type: "image/png"}, %{name: "upload.bin"}] = Request.files(request, "pics")
      assert Enum.sort(Map.keys(Request.all_files(request))) == ["doc", "pics"]
      assert Request.has_file?(request, "doc") and not Request.has_file?(request, "none")
      assert Request.file(request, "none") == nil and Request.files(request, "none") == []
    end

    for {type, body} <- [{"multipart/form-data", "--XX"}, {"multipart/form-data; boundary=XX", "--XX\r\nno end of the headers"}, {"multipart/form-data; boundary=XX", "nothing of it"}, {"multipart/form-data; boundary=\"X X\"", "--X X--"}] do
      assert %{form: form, files: files} = Request.new(headers: %{"content-type" => type}, body: body)
      assert {form, files} == {%{}, %{}}
    end
  end

  test "no more than a thousand parts are read" do
    parts = for n <- 1..1100, do: {~s(Content-Disposition: form-data; name="n#{n}"), "x"}
    assert map_size(multipart(parts).form) == Request.max_multipart_parts()
  end
end
