alias Lyn.Db.{Schema, Table}

%{
  up: fn ->
    Schema.create("users", fn t ->
      t
      |> Table.id()
      |> Table.string("name")
      |> Table.string("email")
      |> Table.unique_col()
      |> Table.string("password_hash")
      |> Table.string("role")
      |> Table.default("member")
      |> Table.string("title")
      |> Table.string("avatar_color")
      |> Table.default("#6366f1")
      |> Table.integer("capacity_pts")
      |> Table.default(20)
    end, if_not_exists: true)

    Schema.create("projects", fn t ->
      t
      |> Table.id()
      |> Table.string("code")
      |> Table.unique_col()
      |> Table.string("name")
      |> Table.string("description")
      |> Table.default("")
      |> Table.string("color")
      |> Table.default("#6366f1")
      |> Table.integer("lead_id")
      |> Table.nullable()
      |> Table.integer("next_seq")
      |> Table.default(101)
      |> Table.integer("created_at")
    end, if_not_exists: true)

    Schema.create("columns", fn t ->
      t
      |> Table.id()
      |> Table.integer("project_id")
      |> Table.string("slug")
      |> Table.string("name")
      |> Table.string("color")
      |> Table.default("#64748b")
      |> Table.integer("wip_limit")
      |> Table.default(0)
      |> Table.integer("position")
      |> Table.default(0)
      |> Table.integer("is_done")
      |> Table.default(0)
      |> Table.index(["project_id", "position"])
    end, if_not_exists: true)

    Schema.create("sprints", fn t ->
      t
      |> Table.id()
      |> Table.integer("project_id")
      |> Table.string("name")
      |> Table.string("goal")
      |> Table.default("")
      |> Table.string("start_date")
      |> Table.string("end_date")
      |> Table.string("status")
      |> Table.default("planned")
      |> Table.index(["project_id", "status"])
    end, if_not_exists: true)

    Schema.create("tasks", fn t ->
      t
      |> Table.id()
      |> Table.integer("project_id")
      |> Table.integer("column_id")
      |> Table.integer("sprint_id")
      |> Table.nullable()
      |> Table.string("code")
      |> Table.unique_col()
      |> Table.string("title")
      |> Table.text("description")
      |> Table.default("")
      |> Table.string("priority")
      |> Table.default("medium")
      |> Table.string("type")
      |> Table.default("feature")
      |> Table.integer("story_points")
      |> Table.default(3)
      |> Table.integer("assignee_id")
      |> Table.nullable()
      |> Table.integer("reporter_id")
      |> Table.nullable()
      |> Table.string("due_date")
      |> Table.nullable()
      |> Table.string("labels")
      |> Table.default("")
      |> Table.integer("position")
      |> Table.default(0)
      |> Table.text("checklist_json")
      |> Table.default("[]")
      |> Table.integer("created_at")
      |> Table.integer("updated_at")
      |> Table.index(["project_id", "column_id", "position"])
      |> Table.index(["sprint_id"])
      |> Table.index(["assignee_id"])
    end, if_not_exists: true)

    Schema.create("task_comments", fn t ->
      t
      |> Table.id()
      |> Table.integer("task_id")
      |> Table.integer("user_id")
      |> Table.text("body")
      |> Table.integer("created_at")
      |> Table.index(["task_id", "created_at"])
    end, if_not_exists: true)

    Schema.create("task_attachments", fn t ->
      t
      |> Table.id()
      |> Table.integer("task_id")
      |> Table.integer("user_id")
      |> Table.string("file_name")
      |> Table.string("storage_path")
      |> Table.string("mime_type")
      |> Table.integer("size_bytes")
      |> Table.default(0)
      |> Table.integer("created_at")
      |> Table.index(["task_id"])
    end, if_not_exists: true)

    Schema.create("activities", fn t ->
      t
      |> Table.id()
      |> Table.integer("project_id")
      |> Table.integer("task_id")
      |> Table.nullable()
      |> Table.string("actor_name")
      |> Table.string("action")
      |> Table.string("summary")
      |> Table.integer("created_at")
      |> Table.index(["project_id", "created_at"])
    end, if_not_exists: true)
  end,
  down: fn ->
    Schema.drop_if_exists("activities")
    Schema.drop_if_exists("task_attachments")
    Schema.drop_if_exists("task_comments")
    Schema.drop_if_exists("tasks")
    Schema.drop_if_exists("sprints")
    Schema.drop_if_exists("columns")
    Schema.drop_if_exists("projects")
    Schema.drop_if_exists("users")
  end
}
