# Lyn Elixir Documentation

Lyn is a web framework for Elixir. Pages, components and the server functions they call are written in `.lynx` files: Elixir with markup in it.

New here? Read [Getting Started](getting-started.md), then [Components](components.md) and [Pages](pages.md). Before you put something online, read [Security](security.md) and [Limits](limits.md).

## Start

| Guide | About |
| --- | --- |
| [Getting Started](getting-started.md) | Install, first page, `lyn.json`, the bootstrap file, `.env`, production |
| [Project Structure](project-structure.md) | The folders, every key of `lyn.json`, and upgrading an older project |
| [Snippets](snippets.md) | Short answers: forms, search, dialogs, tabs, downloads |
| [Command Line](cli.md) | Every `lynx` command |

## Pages and components

| Guide | About |
| --- | --- |
| [Components and State](components.md) | Markup, props, `state()`, events, server functions, `call()` |
| [Pages, Layouts and Navigation](pages.md) | Addresses, parameters, layouts, titles, redirects |
| [Shared State](context.md) | `context()`, and layers with `z_index` |
| [Elixir in the Browser](browser-stdlib.md) | What handlers can use |
| [Ready-Made Components](ui-components.md) | DataTable, Pagination, VirtualList, CrudPanel |

## Server and data

| Guide | About |
| --- | --- |
| [Endpoints and Validation](endpoints.md) | JSON, forms, webhooks, streams, every rule of `validate!` |
| [Database, Models and Migrations](database.md) | SQLite, queries, transactions, models |
| [Caching](cache.md) | Keep values in memory, files or Redis, and answers in the browser |
| [Uploads and Storage](uploads-and-storage.md) | Files, progress, local disks and S3 |
| [Mail](mail.md) | SMTP and mail services, mails as components |
| [Auth, Sessions and Middleware](auth-and-middleware.md) | Sign-in, guards, tokens, OAuth, CORS |
| [Admin Console and Permissions](admin.md) | `/_lyn/admin`, roles and Permission Objects |

## Live data and work in the background

| Guide | About |
| --- | --- |
| [Live Data](live.md) | Lists that update for everyone |
| [Jobs and Schedules](queue-and-schedule.md) | Queue, workers, progress, cron |
| [Microservices](microservices.md) | One app on several servers |
| [Phoenix and Plug](phoenix-and-plug.md) | Lyn inside an application you have |

## While you work

| Guide | About |
| --- | --- |
| [Hot Reloading](hot-reloading.md) | What updates by itself, and what doesn't |
| [Lyn Studio](studio.md) | Routes, database, requests and more at `/_lyn/studio` |
| [Editors](editors.md) | Neovim, Helix, Zed, VS Code |
| [Testing](testing.md) | Requests without a network, mail, jobs, uploads |

## Know before you go online

| Guide | About |
| --- | --- |
| [Security](security.md) | What Lyn does, and what is left to you |
| [Limits](limits.md) | What is missing, and what goes wrong in this version |

The code in these guides is compiled by `test/docs_test.exs`.
