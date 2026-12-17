defmodule Kanban.App.User do
  use Lyn.Db.Model,
    table: "users",
    hidden: ["password_hash"],
    casts: %{"id" => :int, "capacity_pts" => :int}
end

defmodule Kanban.App.ProjectRecord do
  use Lyn.Db.Model,
    table: "projects",
    casts: %{"id" => :int, "lead_id" => :int, "next_seq" => :int, "created_at" => :int}
end

defmodule Kanban.App.ColumnRecord do
  use Lyn.Db.Model,
    table: "columns",
    casts: %{"id" => :int, "project_id" => :int, "wip_limit" => :int, "position" => :int, "is_done" => :int}
end

defmodule Kanban.App.SprintRecord do
  use Lyn.Db.Model,
    table: "sprints",
    casts: %{"id" => :int, "project_id" => :int}
end

defmodule Kanban.App.TaskRecord do
  use Lyn.Db.Model,
    table: "tasks",
    casts: %{
      "id" => :int,
      "project_id" => :int,
      "column_id" => :int,
      "sprint_id" => :int,
      "story_points" => :int,
      "assignee_id" => :int,
      "reporter_id" => :int,
      "position" => :int,
      "created_at" => :int,
      "updated_at" => :int
    }
end
