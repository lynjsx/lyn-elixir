# Microservices

One app can run as several servers. You say which functions belong to which service, and the web server passes calls on to the server that does them. The code stays one project, and without any setup everything runs in one server.

> Start without this. One BEAM node carries a lot, and the [job queue](queue-and-schedule.md) already takes slow work off the web server. It is for parts that need their own machine, or access to something that the web server
> shouldn't have.

## Mark functions

```elixir
# ui/pages/pay.lynx
@service "billing"
@auth
def charge(order_id :: integer) do
  MyApp.Billing.charge(order_id, Auth.user()["id"])
end

def Pay(order :: integer) do
  receipt = state("")

  <main>
    <button onClick={fn -> receipt = charge(order)["number"] end}>Pay</button>
    <p>{receipt}</p>
  </main>
end
```

List what there is:

```bash
lynx split:plan
```

```text
LYN_SPLIT_SERVICES={"billing":["http://127.0.0.1:8081"]}
```

## Run them

Every server runs the same project. Two variables tell them apart, and a third is a secret that they share:

| Variable | On | Holds |
| --- | --- | --- |
| `LYN_SPLIT_SERVICES` | The web server, and services that call others | Where each service is, as JSON: `{"billing": ["http://billing:4001", "http://billing-2:4001"]}` |
| `LYN_SERVICE` | Each service | Its name: `billing` |
| `INTERNAL_SERVICE_KEY` | All | At least 32 random bytes, and not your `APP_KEY` |

```bash
export INTERNAL_SERVICE_KEY="$(openssl rand -hex 32)"

# the service
LYN_SERVICE=billing lynx serve --host=0.0.0.0 --port=4001

# the web server
LYN_SPLIT_SERVICES='{"billing": ["http://billing:4001"]}' lynx serve --port=8080
```

The browser still talks to the web server only. That signs the call and sends it on, with the visitor and their address, so `Auth.user()`, `@auth` and `@rate_limit` work in the service as they do elsewhere. The answer, or the `RpcError`, goes
back the same way.

With several addresses for a service, calls take turns. If one can't be reached or answers with a 500, the next one gets the call, so a function may run twice: make that harmless. When none answers, the visitor gets 503
`All instances of service 'billing' failed`.

`lynx serve --split` prints the services, and starts nothing.

### Addresses

Lyn's HTTP client refuses addresses on this machine and in private networks, so that nobody can make your server call them. The addresses in `LYN_SPLIT_SERVICES` are let through, those exactly, with their scheme, host and port: write them as your services
have them, for example `http://127.0.0.1:8081`, as `split:plan` prints it, `http://10.0.0.5:4001` or `http://billing:4001`. Only `169.254.0.0/16` stays closed, where clouds keep credentials.

## What is passed on, and what isn't

Only calls that come in at `/_lyn/rpc` are: calls from event handlers, and from markup that the browser renders again.

- When a page calls `charge(1)` while it renders, or one server function calls another, that is a plain Elixir call. It runs where it is.
- Endpoints (`@route`) run on the server that gets the request.

So don't count on a service to keep the web server from something: it has all the code, and needs the configuration for whatever it does itself.

## Who may call a service

A service answers only calls that another service signed. Without a signature:

```json
{ "ok": false, "error": "Missing service authorization token" }
```

A signature is good for one call, one service, and a minute. Its pages and endpoints aren't covered: keep services off the internet.

### Keys instead of a secret

With one shared secret, every service can pretend to be any other. With key pairs, each signs with its own:

```bash
lynx service:keygen web
```

```text
LYN_SERVICE_SIGNING_KEY=G0IcL21E72JUiEJJOWnWza03rZlCV7c0J1AE...
LYN_SERVICE_PUBLIC_KEYS=web:GbK98e4OH4sgeHRH/6w+FVb6DCdX8E9t...
```

Give the first line to the service that is named, and to no one else. Give the second to those that it calls; several are separated by commas. The web server has no name of its own and signs as `gateway`, so make its key with
`lynx service:keygen gateway`. A service with public keys refuses the shared secret.

### In your own endpoint

```elixir
# ui/api/internal.lynx
alias Lyn.Service.ServiceAuth

@route "/internal/rates", method: :post
def internal_rates(request :: Request) do
  case ServiceAuth.verify_request(request, audience: "rates", allowed_services: ["billing"]) do
    {:ok, claims} -> %{"caller" => claims["svc"]}
    {:error, status, message} -> raise RpcError.new(message, status)
  end
end
```

The caller makes the token with `ServiceAuth.issue("rates", body, caller: "billing")` and sends it as `Authorization: Bearer <token>`, with exactly that body.

Used signatures are remembered in the memory of one node. If a service runs on several, share them: `ServiceAuth.prevent_replay(fn id, expires -> ... end)`, which returns `true` for an id it hasn't seen.

## Common mistakes

| What you see | Why |
| --- | --- |
| `All instances of service 'billing' failed` | It isn't running at the address in `LYN_SPLIT_SERVICES` |
| `INTERNAL_SERVICE_KEY is not configured`, `Invalid or expired service token` | Both sides need the same key, and clocks that agree to within half a minute |
| `LYN_SPLIT_SERVICES` has no effect | It isn't valid JSON, or it names a service that no function has. Lyn reads it once, at the first request |
| `Microservice mesh hop limit exceeded` | Two services send a call to each other. Check the names in `LYN_SERVICE` |
