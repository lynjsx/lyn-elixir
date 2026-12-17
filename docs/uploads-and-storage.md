# Uploads and Storage

An endpoint with an argument of the type `UploadedFile` takes a file. `call()` sends it from the browser and follows its progress:

```elixir
# ui/pages/photos.lynx
@route "/api/photos", method: :post
@rate_limit max: 30, decay: 60
def upload_photo(file :: UploadedFile) do
  UploadedFile.validate!(file, max_bytes: 5_000_000, allowed_mimes: ["image/png", "image/jpeg", "image/webp"])
  path = UploadedFile.store(file, "photos")

  %{"path" => path, "url" => Storage.temporary_url(path, 600), "name" => file.name, "size" => file.size}
end

@route "/storage/{folder}/{name}"
def show_file(folder :: string, name :: string, expires :: integer, signature :: string) do
  path = "#{folder}/#{name}"

  if not Lyn.Storage.LocalDisk.verify_temporary_url(Storage.disk(), path, expires, signature) do
    raise RpcError.new("This link has expired", 403)
  end

  bytes = Storage.get(path) || raise RpcError.new("No such file", 404)
  Response.make(bytes, "application/octet-stream", 200, %{"Content-Disposition" => "attachment"})
end

def Photos() do
  {photo, _, error, loading, send, progress} = call("/api/photos", method: "POST", lazy: true)

  <main>
    <input type="file" accept="image/*" onChange={fn e -> send.(e.target.files.item(0)) end} />
    {if loading, do: <progress value={progress} max="100"></progress>}
    {if photo, do: <p>Saved <a href={photo["url"]} data-reload>{photo["name"]}</a></p>}
    {if error, do: <p class="error">{error}</p>}
  </main>
end
```

`send.(file)` posts the file in the field `file`, so the endpoint's argument has that name too. `progress` goes from 0 to 100.

A request with a file may be up to 50 MB. The whole file is held in memory while it is handled.

## Check a file

`UploadedFile.validate!(file, options)` answers with 422 when the file doesn't fit, and returns the file when it does:

| Option | Default | Meaning |
| --- | --- | --- |
| `max_bytes` | 10 MB (`10_485_760`) | The largest size. `0` for no limit |
| `allowed_mimes` | any | `"image/png"`, or `"image/*"`. The second doesn't include SVG, which can hold scripts |
| `allowed_extensions` | any | `["csv", "txt"]` |
| `field` | `"file"` | The name in the error messages |

```text
The file MIME type 'text/plain' is not allowed.
The file exceeds maximum allowed size of 5000000 bytes.
```

The type comes from the file's first bytes, not from what the browser says. Only for text is the browser believed, when it says CSV, JSON or Markdown.

## What you get

| | |
| --- | --- |
| `file.name` | The visitor's name for it, without folders and control characters. Show it, but don't use it as a path |
| `file.size`, `file.mime_type` | |
| `UploadedFile.contents(file)` | The bytes |
| `UploadedFile.extension(file)` | The end of its name, `"png"` |
| `UploadedFile.hash(file)` | SHA-256, for finding doubles |
| `UploadedFile.store(file, "photos")` | Saves it under a random name and returns the path: `photos/5d41402abc4b2a76b9719d91.png`. A dangerous extension such as `.html` becomes `.bin` or `.txt` |
| `UploadedFile.store_as(file, "avatars/7.png")` | Saves it under your name |

Both take a disk's name as the last argument.

Make an argument optional with `file :: UploadedFile | nil \\ nil`. For several files, take the request: `Request.files(request, "files")` is a list.
Other fields of the form arrive as arguments, converted from text:

```elixir
@route "/api/documents", method: :post
def upload_document(file :: UploadedFile, title :: string, public :: boolean \\ false) do
  path = UploadedFile.store(file, if(public, do: "public", else: "private"))
  %{"title" => title, "path" => path}
end
```

To send fields along from the browser, make the form yourself: `form = FormData.new()`, `form.append("file", file)`, `form.append("title", title)`, `send.(form)`.

## Storage

`Storage` keeps files on a disk. Without any setup that is the folder `storage/` where you started Lyn. Name your disks in the bootstrap file:

```elixir
alias Lyn.Storage.{LocalDisk, S3Disk}

Lyn.Storage.configure(
  %{
    "local" => LocalDisk.new(Path.expand("../storage", __DIR__)),
    "backup" =>
      S3Disk.new(
        bucket: "my-app",
        region: "eu-west-1",
        access_key: Lyn.Config.Env.require!("S3_KEY"),
        secret_key: Lyn.Config.Env.require!("S3_SECRET")
      )
  },
  "local"
)
```

The second argument is the disk to use when you don't name one.

| Function | |
| --- | --- |
| `Storage.put(path, bytes)` | `Storage.put(path, bytes, %{"Content-Type" => "image/png"}, "backup")` names the type and the disk |
| `Storage.get(path)` | The bytes, or `nil` |
| `Storage.exists?(path)`, `size(path)` | |
| `Storage.delete(path)` | `true` when it was there |
| `Storage.list("photos")` | The paths below a folder, sorted |
| `Storage.url(path)` | Its address, without a signature |
| `Storage.temporary_url(path, 900)` | An address that works for 900 seconds |

All but `put` take the disk's name as the last argument; `temporary_url(path, ttl, method, disk)` has the HTTP method before it.

A path can't leave its disk: `..`, backslashes and links that point elsewhere raise an error.

### Files on your own disk

`LocalDisk` doesn't serve files. `Storage.url` and `temporary_url` make addresses that begin with `/storage` (or with the option `base_url`), and an endpoint of yours
answers them, as `show_file` does above. A part like `{name}` matches one piece of an address, so it needs one argument for each folder.

Temporary addresses are signed with `APP_KEY`, or with the option `signing_key`. Without either:

```text
LocalDisk signing key (APP_KEY) is not configured
```

Never let visitors upload into `public/`. An uploaded `.html` file there would run as a page of your site.

### S3, R2 and MinIO

| Option of `S3Disk.new` | Default | |
| --- | --- | --- |
| `bucket`, `access_key`, `secret_key` | | Required |
| `region` | `"us-east-1"` | `"auto"` for Cloudflare R2 |
| `endpoint` | Amazon's for the region | `"https://<account>.r2.cloudflarestorage.com"`, for example |
| `path_style` | `true` | `false` puts the bucket in the host name |
| `public_url` | none | What `Storage.url` begins with, for a bucket behind a CDN |
| `timeout` | `10.0` | Seconds |

`temporary_url` gives a signed S3 address, valid for up to seven days. With the method `"PUT"`, a browser can upload straight to the bucket with it.

Addresses on your own machine or network, such as a MinIO at `http://localhost:9000`, are refused by Lyn's HTTP client. For tests, pass a function as `http_sender`
that answers requests itself.

## In tests

`Storage.fake()` makes a disk in a temporary folder and uses it from then on. See [Testing](testing.md#uploads).

## Common mistakes

| What you see | Why |
| --- | --- |
| `Network error`, or an empty answer, for an image under `lynx serve` | The development profiler can't record a binary request and takes the connection down. Text files work. Use `lynx serve --no-hot` to try uploads; production isn't affected |
| `Missing required uploaded file 'avatar'` | The field has another name. `call()` always sends `file` |
| `Unsupported Media Type` | The function has no argument of the type `UploadedFile`, or the request isn't `multipart/form-data` |
| 413 `Payload Too Large` | More than 50 MB. Your reverse proxy has a limit of its own too |
| A link to a file opens a 404 page inside your layout | Add `data-reload` to it, so that the browser fetches it |
