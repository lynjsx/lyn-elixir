# Agora: a forum in Lyn Elixir

A full discussion forum built with Lyn Elixir. It stores everything in SQLite, with FTS5 for search. It has voting,
reactions, polls, accepted answers, mentions, notifications, private messages, trust levels, badges and a
moderation queue.

## Run it

From the repository root:

```sh
./bin/lynx serve examples/forum
```

The first request creates `examples/forum/database/forum.sqlite` and seeds it with members, categories, threads,
votes, a poll, flags and two conversations. To start over, delete `examples/forum/database/`.
`FORUM_DATA_DIR` moves the database somewhere else.

## Demo accounts

Every seeded account's password is `agora-demo`. The sign-in page has one-click buttons for the first five.

| User | Role | Good for |
|---|---|---|
| `ada` | Admin | Member admin, roles, suspensions, everything moderators can do |
| `mira` | Moderator | Flag queue, hiding posts, pinning, locking, moving threads, audit log |
| `tomas` | Member | The most reputation, accepted answers and badges |
| `sam` | Member | Opened the solved SQLite thread; has messages waiting |
| `felix` | Member | An ordinary member with a short history |

`priya`, `kenji`, `noor`, `zoe` and `dealsdaily` (a spammer with flagged posts) exist too.
