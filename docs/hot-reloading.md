# Hot Reloading

With `lynx serve`, save a file and the page in the browser changes by itself, in less than a second. There is nothing to set up.

| You save | What happens |
| --- | --- |
| A `.lynx` file | It is compiled, and the page is fetched again and put in place. State, `context()` values and the scroll position stay |
| A file that you move, rename or delete | Its components and functions are gone from the old place. Nothing to restart |
| A `.css` file in `public/` | The stylesheets load again. Nothing else changes |
| The bootstrap file, an `.ex` file, `.env`, `lyn.json`, a migration | Nothing. Restart `lynx serve` |
| Another file in `public/` | Nothing. Reload the page |

State is kept for each component by its name and its place on the page. A state variable whose value has changed its form in your code (a text that became a list) starts again.

## Mistakes

A file that doesn't compile shows its error over the page, and the page below stays as it was. Save the fix and the message goes away:

```text
ui/pages/index.lynx:12:7: Mismatched closing tag: expected </main>, got </div>

Save the fix: the page updates by itself.
```

Mistakes that the Elixir compiler finds show as well, such as `undefined variable "total"`. The terminal has more about them. While any file has a mistake, every page shows it.

An exception while a page renders shows an error page with the source, the stack and the request. Only the development server does this.

## How it works

The browser keeps a connection to `/_lyn/hmr` open. The server looks at the files every 150 milliseconds and sends a fingerprint when they changed. No other program is needed.

A page tells `window` when it was updated:

```html
<script>
  addEventListener('lyn:hot', (event) => console.log(event.detail.changed))
</script>
```

To look at your app from a phone, start `lynx serve --host=0.0.0.0` and open `http://<your machine's IP address>:8080`. Pages reload there too; [Studio](studio.md#who-can-open-it) stays closed to it.
A host name other than `localhost` has to be in `LYN_STUDIO_HOSTS`, or `/_lyn/hmr` refuses it.

## Debug in VS Code

`lynx new` writes a `.vscode` folder. Open the app's folder in VS Code, set a breakpoint in an event handler of a `.lynx` file, and press F5:

| Option | What it does |
| --- | --- |
| **Lyn: browser only** | Starts `lynx serve --reuse`, opens Chrome at `http://127.0.0.1:8080`, and stops at breakpoints in event handlers |

- The development server sends the browser a map from each handler to its lines in the `.lynx` file. It has the text of the handlers' lines, and nothing else of the file. `lynx serve --no-hot` and `lynx start` send no map.
- `lynx` has to be on the `PATH` that VS Code has. Start VS Code with `code .` from a terminal where `lynx help` works.
- A server of this project that runs already is used. If another program has port 8080, the task stops with a message: change the port in both files.
- With DevTools open in that Chrome window, both DevTools and VS Code stop at a breakpoint. Use one of them.
- Breakpoints in code that runs on the server don't work: Elixir's debugger for VS Code doesn't know `.lynx` files. `dbg(value)` in a server function shows a value in the terminal.

For a project without these files, make `.vscode/launch.json`:

```json
{
  "version": "0.2.0",
  "configurations": [
    {
      "name": "Lyn: browser only",
      "type": "chrome",
      "request": "launch",
      "url": "http://127.0.0.1:8080",
      "webRoot": "${workspaceFolder}",
      "preLaunchTask": "lynx serve",
      "skipFiles": ["**/_lyn/**"]
    }
  ]
}
```

and `.vscode/tasks.json`:

```json
{
  "version": "2.0.0",
  "tasks": [
    {
      "label": "lynx serve",
      "type": "shell",
      "command": "lynx serve --reuse",
      "options": { "cwd": "${workspaceFolder}" },
      "isBackground": true,
      "problemMatcher": {
        "owner": "lyn",
        "pattern": { "regexp": "^(__lyn_none__)(\\d+)(.*)$", "file": 1, "line": 2, "message": 3 },
        "background": {
          "activeOnStart": true,
          "beginsPattern": "^__lyn_none__$",
          "endsPattern": "Lyn Elixir dev server (listening on|already running at)"
        }
      }
    }
  ]
}
```

and put `"debug.allowBreakpointsEverywhere": true` in `.vscode/settings.json`, so that VS Code lets you set breakpoints in `.lynx` files.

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
| An edit to a model has no effect | `.ex` files load once, in the bootstrap file. Restart |
