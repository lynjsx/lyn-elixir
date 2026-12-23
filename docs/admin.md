# Admin Console and Permissions

Lyn has a console for the people who run your app, at `/_lyn/admin`. You write functions that list, count, change or import things, and the console makes tables, numbers, charts and forms of them. It also manages **Permission Objects**: who may do what,
by role and group.

It works in development and in production. [Studio](studio.md) is the other one, for you as a developer.

## A first panel

Put `@admin` above a server function:

```elixir
# ui/admin/orders.lynx
@admin group: "Orders", type: :stats, title: "Today", order: 1
def order_stats() do
  %{"open" => db("orders") |> Query.where("status", "open") |> Query.count(), "shop_open" => true}
end

@admin group: "Orders", type: :table, title: "All orders", order: 2, columns: ["id", "customer", "total", "status"]
def order_list(status :: string \\ "") do
  q = db("orders") |> Query.order_by("id", "DESC")
  q = if status == "", do: q, else: Query.where(q, "status", status)
  Query.get(q)
end
```

Start `lynx serve` and open `/_lyn/admin`. The tab **Orders** has both panels.

A function marked `@admin` is for the console: whoever may open the console may run it, and everyone else is refused, at `/_lyn/rpc` and at an address of its own as well. Your app's own code can still call it.

Two things change that:

- **A guard of its own** (`@auth`, `@permission`) decides instead. Such a function can also be used outside the console, by those the guard lets through.
- **`public: true`** opens it to everyone: `@admin group: "Orders", type: :stats, public: true`. Use it for an endpoint that your pages call anyway and that the console only shows.

## Panels

| `type` | Shows | Return |
| --- | --- | --- |
| `:stats` | Big numbers | A map: `%{"open" => 4, "healthy" => true}`. A list of rows inside it becomes a small table |
| `:table` | A table to search, sort and export as CSV | A list of rows, or a map with the rows under `"items"` |
| `:chart` | Bars | Rows with `label` and `value`, and `color` if you like, or a map of numbers |
| `:log` | Events | A list of rows |
| `:detail` | Names and values | A map |
| `:form` | A field for each argument | Anything. Errors of `validate!` show at their fields |
| `:action` | A button, with fields if there are arguments | Anything |
| `:import` | Takes a CSV file, or pasted text, and shows it first | A map of what was done: `%{"imported" => 20}` |
| `:custom` | What fits the answer | Anything |

`stats`, `table`, `chart`, `log` and `detail` load when the tab opens, unless an argument has no default. After a form, an action or an import, they load again.

Words such as `active`, `pending` and `failed` get a color in tables.

### Options

| Option | Default | Meaning |
| --- | --- | --- |
| `group` | Guessed from the address, or `General` | The tab |
| `type` | Guessed from the name | See above |
| `title` | The function's name | |
| `description`, `icon` | none | `icon` is one of the [names below](#tabs) |
| `order` | `100` | Lower comes first |
| `columns` | All | The first columns of a table, in this order, or those of an import |
| `fields` | | Settings for single arguments, see below |
| `confirm` | none | A question to ask first |
| `danger` | `true` when the name has `delete`, `purge`, `reset` or `drop` in it | Makes the button red |
| `submit_label` | By type: `Submit`, `Run Action`, `Import CSV` | The text on the button |
| `auto_load` | By type | Whether to load when the tab opens |
| `ability` | That of `@auth` | Who, of those in the console, sees the panel and may use it |
| `public` | `false` | `true`: anyone may call the function, also without the console |
| `hidden` | `false` | `true` keeps the function out of the console |

### Forms

Each argument becomes a field: a checkbox for `boolean`, a number field for `integer` and `float`, a file field for `UploadedFile`, and text otherwise. Names that contain `email`, `password`, `description` and the like get a fitting field.

```elixir
# ui/admin/new_order.lynx
@admin group: "Orders",
       type: :form,
       title: "New order",
       submit_label: "Create",
       fields: %{
         "status" => %{"options" => ["open", "paid"]},
         "total" => %{"help" => "In euros", "min" => 1}
       }
def create_order(customer :: string, total :: float, status :: string \\ "open") do
  clean =
    validate!(%{"customer" => customer, "total" => total, "status" => status}, %{
      "customer" => "required|max:80",
      "total" => "required|numeric|min:1",
      "status" => "in:open,paid"
    })

  %{"id" => db("orders") |> Query.insert_get_id(clean)}
end
```

A setting in `fields` can be `type`, `label`, `help`, `placeholder`, `required`, `default`, `options`, `min`, `max`, `step` and `rows`. `options` makes a choice of the field. It takes a list (`["open", "paid"]`), a map of value to label
(`%{"de" => "Germany"}`), or a list of maps with `value` and `label`, which keeps its order.

### Import a CSV file

```elixir
# ui/admin/import_orders.lynx
@admin group: "Orders", type: :import, title: "Import orders", submit_label: "Import", columns: ["customer", "total"]
@route "/api/admin/orders/import", method: :post
def import_orders(file :: UploadedFile, dry_run :: boolean \\ false) do
  [_header | lines] = file |> UploadedFile.contents() |> String.split(["\r\n", "\n"], trim: true)

  rows =
    for line <- lines, [customer, total] <- [String.split(line, ",")] do
      %{"customer" => customer, "total" => total, "status" => "open"}
    end

  unless dry_run, do: db("orders") |> Query.insert(rows)
  %{"rows" => length(rows), "imported" => if(dry_run, do: 0, else: length(rows))}
end
```

The console offers a template with the `columns`, shows the first five rows before anything is sent, and puts an **Import CSV** button on the tables of the same tab. This example splits at commas, and so can't read quoted values. The console's **Docs** tab has one that does.

### Endpoints

`@admin` works on functions with `@route` as well. The console then calls the address itself. Parts such as `{id}` are fields of the form, and go into the address.

### Found without `@admin`

Endpoints whose address contains `/admin`, and those whose guard is an ability with `admin` in its name, show up by themselves, with a type and a tab guessed from their names. `@admin hidden: true` keeps one out, and `auto_discover: false` turns it off for
all.

A server function that one of your pages calls is found in the same way, for example one named `admin_ping`. A function with neither an address nor a page that calls it is a helper, and never shows without `@admin`, whatever its name.

Being found this way doesn't close a function: only `@admin` or a guard does. Look through the tabs for functions that show no ability.

## Functions outside of `.lynx` files

Register any function in the bootstrap file. It has no address, and only the console can call it:

```elixir
alias Lyn.Admin

Admin.register("clear_reports", fn args -> %{"removed" => MyApp.Reports.clear(args["older_than"])} end,
  group: "Maintenance",
  type: "action",
  title: "Clear old reports",
  confirm: "Remove them now?",
  danger: true,
  submit_label: "Clear",
  fields: [
    {"older_than", %{"type" => "number", "label" => "Older than (days)", "required" => true, "default" => 30}}
  ]
)
```

The function takes nothing, the arguments as a map, or the arguments and the request. It takes the options of `@admin`. `fields` names its arguments, as the function itself can't: a list of pairs keeps their order.

## Tabs

```elixir
Lyn.Admin.group("Orders", icon: "table", order: 1, description: "What people bought")
Lyn.Admin.group("Maintenance", icon: "settings", order: 9)
```

Icons: `dashboard`, `users`, `tasks`, `settings`, `table`, `stats`, `chart`, `form`, `action`, `log`, `detail`, `import`, `upload`, `download`, `shield`, `database`, `mail`, `key`, `layers`, `folder`, `terminal`, `spreadsheet`, `book`.

Without an icon, a tab gets one that fits its name. Names that differ only in capitals are one tab.

## Who gets in

### In development

Under `lynx serve` the console only answers your own machine, by [the rules of Studio](studio.md#who-can-open-it). Without a users table it is open to you. With one, you sign in with an account, or pick one from a list without a password: **Quick sign-in**. The list has the accounts whose `role` is `admin`, `super`, `superadmin`, `super_admin` or `owner`.

Quick sign-in is there only while nothing else decides who gets in: not with a password in the environment, a `guard`, an `ability` or `authenticate`. It also needs an address that no other website can have: `localhost`, a name ending in `.localhost`, `127.0.0.1` or `[::1]`. A name in `LYN_STUDIO_HOSTS` or `allowed_hosts` isn't enough for it. Such a session ends as soon as one of these no longer holds.

That list is only for you, at this computer:

- The address in the browser has to be `localhost`, a name ending in `.localhost`, `127.0.0.1` or `[::1]`. A name in `LYN_ADMIN_HOSTS` or `allowed_hosts` isn't enough.
- It is gone once `LYN_ADMIN_PASSWORD` or `LYN_ADMIN_PASSWORD_HASH`, `ability`, `guard` or `authenticate` is set. Sign in with that instead. A sign-in made from the list ends then too.
- Visitors of a tunnel or proxy that says whom it connects for (ngrok and cloudflared do) don't get it, and without one of these settings they don't get the console at all.

To show the console to somebody through a tunnel, set `LYN_ADMIN_PASSWORD`, and put the tunnel's name in `LYN_ADMIN_HOSTS`: in development, the console answers only at `localhost`, at addresses in numbers and at the names you list there, with a password too.

**Tunnels and proxies that pass on no address open the console to everyone they let in.** [Which those are, and what a proxy of your own has to send](studio.md#tunnels-and-proxies).

### In production

Say in `lyn.json` who may enter, and [`lynx start`](getting-started.md#production) has the console:

```json
{ "sources": { "ui": "App.Ui" }, "bootstrap": "app/boot.exs", "admin": { "ability": "admin", "title": "Tea House" } }
```

It takes `ability`, `title`, `allowed_hosts`, `require_login`, `built_in_login`, `auto_discover`, `include_all` and `prefix` of the table below. `"admin": true` is for a password in the environment. Without `admin` there is no console.

In a [script of your own](getting-started.md#a-script-of-your-own):

```elixir
app =
  Lyn.app("lyn.json")
  |> Lyn.Http.App.admin(ability: "admin", title: "Tea House", allowed_hosts: ["admin.example.com"])
```

Being signed in to your app is not enough to get in. Who is, depends on what you pass:

| Set up with | Gets in |
| --- | --- |
| `ability: "admin"` | Accounts for which the ability holds, through a [gate](auth-and-middleware.md#abilities) or a permission. The name of their role alone doesn't count |
| `LYN_ADMIN_PASSWORD_HASH` in the environment | Who signs in at the console with that password |
| `authenticate: fn ... end` | Who signs in at the console and is accepted by it |
| `guard: fn ... end` | Requests for which it returns `true` |

| Option | Meaning |
| --- | --- |
| `ability: "admin"` | Who may enter, see above. Those who are signed in to the app already don't sign in again |
| `guard: fn request -> ... end` | Must return `true`. It replaces the login |
| `authenticate: fn email, password -> ... end` | Checks the login yourself. Return the user as a map, `true`, or `false`. With `ability`, the user has to have that too |
| `title` | The name at the top. Without it, the `name` of `lyn.json` and "Admin" |
| `built_in_login` | `false`: people without a session go to your own sign-in page (`login_redirect` of `Lyn.Auth.configure`) instead of the console's |
| `prefix` | Another address than `/_lyn/admin` |
| `allowed_hosts` | The host names it answers on. `LYN_ADMIN_HOSTS` does the same |
| `auto_discover`, `include_all` | Find functions by their names (`true`); show every endpoint and function (`false`) |
| `require_login` | `true` or `false` instead of deciding by the options above. With `false`, a `guard` or an `ability` decides alone. Without those, the console answers only your own machine in development, and nobody in production: a password that nobody is asked for keeps nobody out |

Without any gate, the app refuses to start in production:

```text
App.admin/2 without guard, ability, authenticate, or LYN_ADMIN_PASSWORD* is refused in production (LYN_ENV/APP_ENV=production)
```

People sign in at `/_lyn/admin/login`, with their email and password from the [users table](auth-and-middleware.md#sign-in). After ten attempts in a minute from one address, or twenty in five minutes for one account, it makes them wait. An address that has signed in to an account before isn't held up by what others try with it.

While the database with the users can't be read, nobody gets in, in development neither: pages answer 403 with the reason, the API 503, and the server's log has the error. With a `guard` or `require_login: false` the console goes on; behind a guard, people get only the functions that ask for no ability while nobody can tell who they are. With `LYN_ADMIN_PASSWORD_HASH` it goes on when sessions are kept elsewhere, not in that same database.

A login is checked again at every request. When an account loses its role, is deleted or gets another password, it is out at once, and so is everyone who used `LYN_ADMIN_PASSWORD*` when that changes. A session that was ended stays ended: when the account gets its role back, it has to sign in again.

`LYN_ADMIN_PASSWORD_HASH` holds what `Lyn.Auth.hash("...")` gives, and `LYN_ADMIN_EMAIL` the name to sign in with, `admin` otherwise. With these set, the users table isn't asked. In your functions, `Auth.user()` is then
`%{"email" => "admin", "name" => "Admin", "role" => "admin"}`, without an id.

### Who may change roles

Opening the console isn't enough for **Access Control**, or a support account could give itself every permission. It takes one of these:

- an administrator: an account with an admin role as listed above, or with the ability or permission `admin` or `*`; the password from the environment; or a request that your `guard` let in
- the permission `admin.rbac`. Such a person can only give, take away and edit permissions that they hold themselves

## Permission Objects

A permission is a name such as `orders.refund`. Roles hold permissions, and people have roles. You check the name in your code, and decide in the console who has it.

### Check them

| Where | How |
| --- | --- |
| An element or a component in markup | `permission="orders.refund"` |
| A page, an endpoint, a server function or a component | `@permission "orders.refund"` |
| In code | `is_allowed("orders.refund")`, or `isAllowed` |

```elixir
# ui/pages/order_tools.lynx
@permission "orders.refund", label: "Give refunds", group: "Orders"
def refund(id :: integer) do
  db("orders") |> Query.where("id", id) |> Query.update(%{"status" => "refunded"})
  true
end

def OrderTools() do
  done = state(false)

  <main>
    <button permission="orders.refund" onClick={fn -> done = refund(1) end}>Refund</button>
    <a permission="orders.export|orders.manage" href="/orders.csv">Export</a>
    <p>{if is_allowed("orders.view_totals"), do: "Total: EUR 42", else: "Ask for access to see totals."}</p>
    <p>{if done, do: "Refunded"}</p>
  </main>
end
```

- Someone without the permission doesn't get the element at all.
- Hiding a button protects nothing: the function behind it needs its own `@permission`.
- `"a|b"` means one of them is enough.
- `label`, `group` and `description` describe the permission in the console. On a component, `fallback: "<p>Not for you</p>"` is shown to those without it.

Guests have no permissions. The names a visitor has are also in the page, so that the browser can decide the same when it renders again.

### Give them

In the console, **Access Control** lists all permissions that it finds in your `.lynx` files, with the files that use them. Make roles there, tick their permissions, and give roles to groups of people. Choose a person to see what they may do, and through which role.

Or do it in code, for example once when the app is set up:

```elixir
alias Lyn.Permissions

Permissions.define("reports.view", label: "See reports", group: "Reports")

if Permissions.list_roles() == [] do
  Permissions.create_role("Administrator", slug: "admin", permissions: ["*"])
  support = Permissions.create_role("Support", slug: "support", permissions: ["orders.*", "reports.view"])
  Permissions.create_user_group("Evening team", role_ids: [support["id"]], member_ids: ["4", "7"])
end
```

A person has the permissions of:

| | |
| --- | --- |
| The role whose `slug` is in their `role` column | A user with `role = "support"` has the role Support |
| Roles given to them | `Permissions.assign_role_to_user(user_id, role_id)` |
| Roles of their groups | |
| `permissions` in their user map | For users that don't come from the database |

`*` is everything, and `orders.*` is everything that begins with `orders.`.

The roles are in seven tables whose names begin with `lyn_`, made when the first role is. Changes count from the next request on.

To decide in another way, for example from a service of your company, give a function that returns the names:

```elixir
Lyn.Permissions.resolve_using(fn user -> if user, do: MyApp.Directory.permissions(user["email"]), else: [] end)
```

`Auth.can?("orders.refund")` and `@auth "orders.refund"` ask permissions too, when there is no [gate](auth-and-middleware.md#abilities) with that name.

## Common mistakes

| What you see | Why |
| --- | --- |
| `Forbidden` in a panel, though you are in | The function has `@auth "admin"`, and no gate or permission named `admin` says yes. A `role` column alone isn't enough |
| `Forbidden: only for the admin console` | A page of your app calls a function marked `@admin`. Give it a guard of its own, or `public: true` |
| The console says that it needs a guard, an ability, an authenticator or `LYN_ADMIN_PASSWORD_HASH` | It runs in production, and nothing says who may enter: see [In production](#in-production) |
| `Signed-in account lacks the required 'admin' permission.` | Neither a gate nor a permission named like the `ability` says yes to this account |
