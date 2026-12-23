# Hot Reloading

With `lynx serve`, save a file and the page in the browser changes by itself, in less than a second. There is nothing to set up.

| You save | What happens |
| --- | --- |
| A `.lynx` or `.lex` file | It is compiled, and the page is fetched again and put in place. State, `context()` values and the scroll position stay |
| A file that you move, rename or delete | Its components and functions are gone from the old place. Nothing to restart |
| A `.css` file in `public/` | The stylesheets load again. Nothing else changes |
| The bootstrap file, an `.ex` file, `.env`, `lyn.json`, a migration | Nothing. Restart `lynx serve` |
| Another file in `public/` | Nothing. Reload the page |

`lynx start` reads the files once, when it starts: restart it after a change.

State is kept for each component by its name and its place on the page. A state variable whose value has changed its form in your code (a text that became a list) starts again.

## Mistakes

A file that doesn't compile shows its error over the page, and the page below stays as it was. Save the fix and the message goes away:

```text
ui/pages/index.lynx:12:7: Mismatched closing tag: expected </main>, got </div>

Save the fix: the page updates by itself.
```

Mistakes that the Elixir compiler finds show as well, such as `undefined variable "total"`. The terminal has more about them. While any file has a mistake, every page shows it.

An exception while a page renders shows an error page with the source, the stack and the request, to you: a visitor at this computer. Everybody else, such as a phone in your network or a visitor of a tunnel, reads that something went wrong and that the details are in the terminal. The same goes for the messages of server functions and endpoints. Passwords and keys in what it shows are masked. Only the development server does this.

The source maps, with which the browser's debugger shows your `.lynx` files, come only with pages that you open on your own machine, at an address that Studio answers at too: they hold whole files, server functions included.

## How it works

The browser keeps a connection to `/_lyn/hmr` open. The server looks at the files every 150 milliseconds and sends a fingerprint when they changed. No other program is needed.

A page tells `window` when it was updated:

```html
<script>
  addEventListener('lyn:hot', (event) => console.log(event.detail.changed))
</script>
```

To look at your app from a phone, start `lynx serve --host=0.0.0.0` and open `http://<your machine's IP address>:8080`. Pages reload there too; [Studio](studio.md#who-can-open-it) stays closed to it. `/_lyn/hmr` tells such a visitor only that a file changed: no names, no content.
A host name other than `localhost` has to be in `LYN_STUDIO_HOSTS`, or `/_lyn/hmr` refuses it.

## Switch it off

`lynx serve --no-hot` starts without it, and without Studio. In production it can't run: `App.hot/2 (HMR & dev tooling) is refused in production`.

In a [script of your own](getting-started.md#a-script-of-your-own), switch it on with `App.hot`:

```elixir
app = Lyn.app("lyn.json")
app = if Lyn.Config.Env.is_production?(), do: app, else: Lyn.Http.App.hot(app)
```

## Common mistakes

| What you see | Why |
| --- | --- |
| A change has no effect | Is the file in one of the `sources` of `lyn.json`? `lynx list` shows what was found |
| Pages don't reload behind a proxy of your own | It has to send the `Host` you browse to, see [Tunnels and proxies](studio.md#tunnels-and-proxies) |
| An edit to a model has no effect | `.ex` files load once, in the bootstrap file. Restart |
