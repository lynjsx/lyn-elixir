# Mail

Build a message and send it:

```elixir
alias Lyn.Mail.{Mailer, Message}

Message.make()
|> Message.to("ada@example.com", "Ada")
|> Message.subject("Your order is on its way")
|> Message.text("It should arrive on Friday.")
|> Mailer.send()
```

`Mailer.send` returns the message's id, or raises when it can't be delivered.

## Set it up

Choose how mail leaves, in the bootstrap file:

```elixir
alias Lyn.Config.Env
alias Lyn.Mail.Mailer

Mailer.configure(default_from: {"hello@example.com", "Tea House"})

Mailer.use_smtp(
  host: Env.get("SMTP_HOST"),
  port: 587,
  username: Env.get("SMTP_USER"),
  password: Env.get("SMTP_PASSWORD")
)
```

| Function | Sends with |
| --- | --- |
| `Mailer.use_smtp(options)` | A mail server |
| `Mailer.use_resend(api_key)` | Resend |
| `Mailer.use_postmark(token)` | Postmark |
| `Mailer.use_mailgun(api_key, "mg.example.com")` | Mailgun. `base_url: "https://api.eu.mailgun.net/v3"` for Europe |
| `Mailer.use_log("storage/mail.log")` | Nothing: it writes messages to a file, readable by you only |

Without any of them, a message goes nowhere in development, and in production sending raises `No mail transport configured in production`.

| SMTP option | Default | |
| --- | --- | --- |
| `host`, `port` | `"127.0.0.1"`, `587` | |
| `username`, `password` | none | No login without a username |
| `encryption` | `:tls` | `:tls` starts plain and must switch to TLS, `:ssl` is TLS from the start (port 465), `:none` is plain text |
| `helo_host` | `"lyn.local"` | The name the app introduces itself with. Some servers want a real one |
| `timeout` | `10.0` | Seconds |

A server that doesn't offer TLS is refused, and so is one whose certificate isn't valid:

```text
SMTP server does not advertise STARTTLS (downgrade refused)
```

Use `encryption: :none` only for a test server on your own machine, such as Mailpit on port 1025.

## Write it as a component

A `.lynx` component makes the HTML. The plain text comes from it, unless you set one:

```elixir
# ui/mail/order_shipped.lynx
def OrderShipped(name, items, url) do
  <div style="font-family:sans-serif;color:#333">
    <h1>Hello {name}</h1>
    <p>We sent you:</p>
    <ul>{for item <- items, do: <li>{item}</li>}</ul>
    <p><a href={url}>Follow your parcel</a></p>
  </div>
end
```

```elixir
alias Lyn.Mail.{Mailer, Message}

Message.make()
|> Message.to("ada@example.com")
|> Message.subject("Your order is on its way")
|> Message.component("OrderShipped", %{"name" => "Ada", "items" => ["Mug", "Tea"], "url" => "https://example.com/t/7"})
|> Mailer.send()
```

Mail programs run no JavaScript, so keep state and handlers out, write styles in `style`, and use whole addresses.

## The message

| Function | |
| --- | --- |
| `from(m, email, name)` | Who it is from. Otherwise `default_from` |
| `to`, `cc`, `bcc`, `reply_to` | `to`, `cc` and `bcc` can be called more than once |
| `subject`, `text`, `html` | |
| `component(m, name, props)` | HTML from a component |
| `attach(m, path, name, type)`, `attach_data(m, bytes, name, type)` | Files. The type is `application/octet-stream` unless you give one |
| `header(m, name, value)` | Any other header |

Addresses are checked, and a line break in a name or a subject raises: text from a visitor can't add headers of its own.

> **The HTTP services get less.** Resend gets no attachments and no extra headers. Postmark and Mailgun get neither these nor `cc`, `bcc` and `reply_to`. Lyn leaves them out without
> an error. Use SMTP, which these services offer too, when you need them.

## In the background

Sending takes a second or more. Let the [job queue](queue-and-schedule.md) do it:

```elixir
def order_shipped(email :: string) do
  alias Lyn.Mail.{Mailer, Message}

  Message.make()
  |> Message.to(email)
  |> Message.subject("On its way")
  |> Message.text("Friday.")
  |> Mailer.queue()

  nil
end
```

The job goes to the queue named `mail`. A worker has to look there: `lynx queue:work --queue=mail,default`. A message that fails is tried three times.

> A worker in another process doesn't know how to send a queued message until it has queued one itself: the job fails with `No queue handler registered for job '_lyn_mail_send'`.
> Register it in the bootstrap file, which every worker runs:
>
> ```text
> Lyn.Queue.register("_lyn_mail_send", fn payload -> payload |> Lyn.Mail.Message.from_map() |> Lyn.Mail.Mailer.send() end)
> ```

## In tests

`Mailer.fake()` keeps messages instead of sending them. `Mailer.sent()` lists them, and `Mailer.assert_sent` fails when none fits:

```elixir
alias Lyn.Mail.Mailer

Mailer.fake()
MyApp.Orders.ship(7)
message = Mailer.assert_sent(fn m -> m.subject =~ "on its way" end)
true = message.text =~ "Friday"
```

## Common mistakes

| Message | Cause |
| --- | --- |
| `Mail message requires a From address` | Set `default_from`, or call `Message.from` |
| `Invalid email address: "Ada <ada@example.com>"` | The name goes in the next argument: `Message.to(m, "ada@example.com", "Ada")` |
| `SMTP connect failed: :econnrefused` | Nothing listens there. Many hosts block port 25 and sometimes 587 |
