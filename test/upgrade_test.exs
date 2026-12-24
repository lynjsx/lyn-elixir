defmodule Lyn.UpgradeTest do
  @moduledoc """
  The database that an app kept under Lyn Elixir 0.4.1 is opened by this version: nothing in it is lost, and it goes on. The
  other tests all begin with a new one, so they can't see what only an older version wrote.
  """
  use ExUnit.Case, async: false

  alias Lyn.{Auth, Db, Live, Permissions, Queue}
  alias Lyn.Db.{Migrator, Query}
  alias Lyn.Http.{App, Request}
  alias Lyn.Test.DevApp

  @sql ~S"""
  CREATE TABLE "_lyn_migrations" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "migration" TEXT NOT NULL UNIQUE, "batch" INTEGER NOT NULL,
    "ran_at" TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP);
  CREATE TABLE "users" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "name" TEXT NOT NULL, "email" TEXT NOT NULL UNIQUE, "password" TEXT NOT NULL,
    "role" TEXT NOT NULL DEFAULT 'member', "created_at" TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP, "updated_at" TEXT);
  CREATE TABLE "lyn_permission_objects" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "perm_key" TEXT NOT NULL UNIQUE, "label" TEXT NOT NULL DEFAULT '',
    "category" TEXT NOT NULL DEFAULT 'General', "description" TEXT, "is_custom" INTEGER NOT NULL DEFAULT 1,
    "created_at" TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP, "updated_at" TEXT);
  CREATE TABLE "lyn_roles" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "slug" TEXT NOT NULL UNIQUE, "name" TEXT NOT NULL, "description" TEXT,
    "is_system" INTEGER NOT NULL DEFAULT 0, "created_at" TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP, "updated_at" TEXT);
  CREATE TABLE "lyn_role_permissions" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "role_id" INTEGER NOT NULL, "permission_key" TEXT NOT NULL);
  CREATE UNIQUE INDEX "lyn_role_permissions_role_id_permission_key_uniq" ON "lyn_role_permissions" ("role_id", "permission_key");
  CREATE TABLE "lyn_user_groups" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "slug" TEXT NOT NULL UNIQUE, "name" TEXT NOT NULL, "description" TEXT,
    "created_at" TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP, "updated_at" TEXT);
  CREATE TABLE "lyn_user_group_members" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "group_id" INTEGER NOT NULL, "user_id" TEXT NOT NULL);
  CREATE UNIQUE INDEX "lyn_user_group_members_group_id_user_id_uniq" ON "lyn_user_group_members" ("group_id", "user_id");
  CREATE TABLE "lyn_group_roles" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "group_id" INTEGER NOT NULL, "role_id" INTEGER NOT NULL);
  CREATE UNIQUE INDEX "lyn_group_roles_group_id_role_id_uniq" ON "lyn_group_roles" ("group_id", "role_id");
  CREATE TABLE "lyn_user_roles" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "user_id" TEXT NOT NULL, "role_id" INTEGER NOT NULL);
  CREATE UNIQUE INDEX "lyn_user_roles_user_id_role_id_uniq" ON "lyn_user_roles" ("user_id", "role_id");
  CREATE TABLE "_lyn_jobs" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "queue" TEXT NOT NULL DEFAULT 'default', "name" TEXT NOT NULL,
    "payload" TEXT NOT NULL, "attempts" INTEGER NOT NULL DEFAULT 0, "max_attempts" INTEGER NOT NULL DEFAULT 3, "priority" INTEGER NOT NULL DEFAULT 0,
    "available_at" INTEGER NOT NULL, "reserved_at" INTEGER, "reserved_by" TEXT, "unique_key" TEXT, "last_error" TEXT, "created_at" INTEGER NOT NULL,
    "owner" TEXT);
  CREATE INDEX "_lyn_jobs_queue_available_at_reserved_at_idx" ON "_lyn_jobs" ("queue", "available_at", "reserved_at");
  CREATE INDEX "_lyn_jobs_queue_unique_key_idx" ON "_lyn_jobs" ("queue", "unique_key");
  CREATE TABLE "_lyn_job_unique_keys" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "queue" TEXT NOT NULL, "unique_key" TEXT NOT NULL,
    "job_id" INTEGER NOT NULL, "created_at" INTEGER NOT NULL);
  CREATE UNIQUE INDEX "_lyn_job_unique_keys_queue_unique_key_uniq" ON "_lyn_job_unique_keys" ("queue", "unique_key");
  CREATE TABLE "_lyn_failed_jobs" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "queue" TEXT NOT NULL DEFAULT 'default', "name" TEXT NOT NULL,
    "payload" TEXT NOT NULL, "attempts" INTEGER NOT NULL DEFAULT 0, "exception_class" TEXT NOT NULL, "error_message" TEXT NOT NULL, "trace" TEXT,
    "failed_at" INTEGER NOT NULL);
  CREATE INDEX "_lyn_failed_jobs_queue_failed_at_idx" ON "_lyn_failed_jobs" ("queue", "failed_at");
  CREATE TABLE "_lyn_job_progress" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "job_id" INTEGER NOT NULL UNIQUE, "queue" TEXT NOT NULL DEFAULT 'default',
    "name" TEXT NOT NULL, "status" TEXT NOT NULL DEFAULT 'pending', "progress" INTEGER NOT NULL DEFAULT 0, "message" TEXT, "result" TEXT, "error" TEXT,
    "updated_at" INTEGER NOT NULL, "expires_at" INTEGER NOT NULL, "owner" TEXT);
  CREATE INDEX "_lyn_job_progress_status_updated_at_idx" ON "_lyn_job_progress" ("status", "updated_at");
  CREATE INDEX "_lyn_job_progress_expires_at_idx" ON "_lyn_job_progress" ("expires_at");
  CREATE TABLE "_lyn_live_events" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "channel" TEXT NOT NULL, "event" TEXT NOT NULL DEFAULT 'change',
    "payload" TEXT, "created_at" INTEGER NOT NULL);
  CREATE INDEX "_lyn_live_events_channel_id_idx" ON "_lyn_live_events" ("channel", "id");
  CREATE INDEX "_lyn_live_events_created_at_idx" ON "_lyn_live_events" ("created_at");
  CREATE TABLE _lyn_sessions (id TEXT PRIMARY KEY, data TEXT NOT NULL, expires_at INTEGER NOT NULL);
  CREATE INDEX _lyn_sessions_expires ON _lyn_sessions (expires_at);
  CREATE TABLE _lyn_rate_limits (id TEXT PRIMARY KEY, hits INTEGER NOT NULL, expires_at INTEGER NOT NULL);
  CREATE INDEX _lyn_rate_limits_expires ON _lyn_rate_limits (expires_at);
  CREATE TABLE _lyn_used_tokens (id TEXT PRIMARY KEY, expires_at INTEGER NOT NULL);
  CREATE INDEX _lyn_used_tokens_expires ON _lyn_used_tokens (expires_at);
  INSERT INTO _lyn_migrations VALUES (1, '2026_01_01_000001_create_users_table.exs', 1, '2026-12-23 16:21:09'), (2,
    '2026_01_02_000001_create_notes_table.exs', 1, '2026-12-23 16:21:09');
  INSERT INTO users VALUES (1, 'Ann', 'ann@x.example', 'x', 'admin', '2026-12-23 16:21:13', NULL), (2, 'Ed', 'ed@x.example', 'x', 'editor',
    '2026-12-23 16:21:13', NULL), (3, 'Greta', 'greta@x.example', 'x', 'member', '2026-12-23 16:21:13', NULL), (4, 'Sue', 'sue@x.example', 'x',
    'support', '2026-12-23 16:21:14', NULL), (5, 'Una', 'una@x.example', 'x', 'member', '2026-12-23 16:21:14', NULL);
  INSERT INTO lyn_permission_objects VALUES (1, 'refunds.issue', 'Issue refunds', 'Refunds', '', 1, '2026-12-23 16:21:14', '2026-12-23 16:21:14');
  INSERT INTO lyn_roles VALUES (1, 'editor', 'Editor', 'writes', 0, '2026-12-23 16:21:14', '2026-12-23 16:21:14'), (2, 'manager', 'Manager', '', 0,
    '2026-12-23 16:21:14', '2026-12-23 16:21:14');
  INSERT INTO lyn_role_permissions VALUES (1, 1, 'reports.view'), (2, 1, 'pages.edit'), (3, 2, 'refunds.*');
  INSERT INTO lyn_user_groups VALUES (1, 'helpers', 'Helpers', '', '2026-12-23 16:21:14', '2026-12-23 16:21:14');
  INSERT INTO lyn_user_group_members VALUES (1, 1, '3');
  INSERT INTO lyn_group_roles VALUES (1, 1, 2);
  INSERT INTO lyn_user_roles VALUES (1, '5', 2);
  INSERT INTO _lyn_jobs VALUES (2, 'default', 'note', '{"text":"waiting é"}', 0, 3, 0, {now}, NULL, NULL, NULL, NULL, {now}, NULL), (3, 'default',
    'note', '{"text":"delayed"}', 0, 3, 0, 4102444800, NULL, NULL, NULL, NULL, {now}, NULL), (4, 'default', 'note', '{"text":"unique"}', 0, 3, 0,
    {now}, NULL, NULL, 'u1', NULL, {now}, NULL), (5, 'mails', 'note', '{"text":"mails"}', 0, 3, 0, {now}, NULL, NULL, NULL, NULL, {now}, '2');
  INSERT INTO _lyn_job_unique_keys VALUES (1, 'default', 'u1', 4, {now});
  INSERT INTO _lyn_failed_jobs VALUES (1, 'default', 'boom', '{"x":1}', 1, 'RuntimeError', 'no luck', '', {now});
  INSERT INTO _lyn_job_progress VALUES (1, 5, 'mails', 'note', 'pending', 0, NULL, NULL, NULL, {now}, 4102444800, '2');
  INSERT INTO _lyn_live_events VALUES (2, 'news', 'change', '{"n":0}', {now}), (3, 'news', 'change', '{"n":1}', {now}), (4, 'news', 'change',
    '{"n":2}', {now}), (5, 'news', 'change', '{"n":3}', {now}), (6, 'news', 'change', '{"n":4}', {now});
  INSERT INTO _lyn_sessions VALUES ('44f5bd1b2ff6653c7bc26538e58f6b0c336e344eab53c3502996ad6b7aaac4cb',
    '{"_lyn_auth_id":2,"_lyn_csrf":"a92da84d39901dc80eb26e3a911eb274bae77e0abda4a51d799b38a05647bfd6"}', 4102444800);
  """
  # (the session in it is stored under the hash of this cookie)
  @cookie "406ae1a944d2fe8b97cf47c32cfae3d9ae133051bf17027801b86dc7bd3baf69"

  setup do
    DevApp.reset()
    dir = DevApp.folder(%{"ui/api.lynx" => ~s|@route "/me"\ndef me(), do: %{"name" => Auth.user()["name"]}\n|})
    now = System.system_time(:second)
    connect(dir)
    for sql <- @sql |> String.replace("{now}", to_string(now)) |> String.split(";\n", trim: true), String.trim(sql) != "", do: Db.statement(sql)
    {:ok, dir: dir, now: now}
  end

  # As a start of the server does
  defp connect(dir) do
    Db.connect("sqlite:" <> Path.join(dir, "app.sqlite"), wal: true)
    Auth.keep_in(:database)
    Auth.configure(table: "users")
  end

  test "people keep their rights and stay signed in, at every start", %{dir: dir} do
    # (a start may leave something behind that the next one can't take)
    for start <- 1..2 do
      DevApp.reset()
      connect(dir)
      Permissions.ensure_tables()
      may = Db.table("users") |> Query.get() |> Map.new(&{&1["name"], &1 |> Permissions.effective_permissions() |> Enum.sort()})
      # By the account's role, the group, no role that exists, and a role of their own
      assert may == %{"Ann" => [], "Ed" => ["pages.edit", "reports.view"], "Greta" => ["refunds.*"], "Sue" => [], "Una" => ["refunds.*"]}, "start #{start}"
      assert [%{"slug" => "helpers", "memberIds" => ["3"], "roleIds" => [2]}] = Permissions.list_user_groups()

      app = dir |> Lyn.Project.from_dir() |> App.new()
      answer = App.handle(app, Request.new(method: "GET", uri: "/me", cookies: %{"lyn_session" => @cookie}, raw_peer: "127.0.0.1", ip: "127.0.0.1"))
      assert JSON.decode!(answer.body) == %{"name" => "Ed"}
    end
  end

  test "waiting jobs run once, the failed one can run again, the delayed one waits", %{now: now} do
    me = self()
    Queue.register("note", fn job -> send(me, job["text"]) end)
    Queue.register("boom", fn _ -> send(me, "boom") end)
    assert %{"pending" => 3, "delayed" => 1, "reserved" => 0, "failed" => 1} = Queue.stats()
    assert [%{"name" => "boom", "error_message" => "no luck", "failed_at" => ^now}] = Queue.failed()
    assert Queue.is_owner?(5, 2)
    assert Queue.dispatch("note", %{"text" => "again"}, unique_key: "u1") == 4

    assert Queue.work("default,mails", stop_when_empty: true) == 3
    for text <- ["waiting é", "unique", "mails"], do: assert_received(^text)
    assert Queue.work("default,mails", stop_when_empty: true) == 0
    assert [_] = Queue.retry_all()
    assert Queue.work("default", stop_when_empty: true) == 1
    assert_received "boom"
    assert %{"pending" => 0, "delayed" => 1, "failed" => 0} = Queue.stats()
  end

  test "live events go on with higher numbers" do
    Live.channel("news", fn _ -> true end)
    assert Live.latest_cursor() == 6
    Live.publish("news", %{"n" => "new"})
    assert %{"cursor" => id, "events" => [%{"id" => id, "payload" => %{"n" => "new"}}]} = Live.since(["news"], 6)
    assert id > 6 and Live.latest_cursor() == id
  end

  test "only the migration that waited runs, and it can be undone alone", %{dir: dir} do
    table = fn name -> "%{up: fn -> Lyn.Db.statement(\"CREATE TABLE #{name} (id INTEGER)\") end, down: fn -> Lyn.Db.statement(\"DROP TABLE #{name}\") end}" end

    DevApp.write(dir, %{
      "migrations/2026_01_01_000001_create_users_table.exs" => table.("users"),
      "migrations/2026_01_02_000001_create_notes_table.exs" => table.("notes"),
      "migrations/2026_12_24_000002_create_more_table.exs" => table.("more")
    })

    all = Migrator.new(Path.join(dir, "migrations"))
    assert Migrator.migrate(all) == ["2026_12_24_000002_create_more_table.exs"]
    assert Migrator.migrate(all) == []
    assert Migrator.rollback(all) == ["2026_12_24_000002_create_more_table.exs"]
  end
end
