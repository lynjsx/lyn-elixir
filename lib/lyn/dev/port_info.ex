defmodule Lyn.Dev.PortInfo do
  @moduledoc """
  What Studio's and the Admin Console's pages show that differs between Lyn ports: the framework's name, its language and
  file extension, the sections this port has, and texts and code samples in Elixir. The pages themselves (`priv/ui`) are
  the same files in every port; docs/studio-api.md of lyn-php describes them.

  Texts are trusted HTML written here, never something a user typed: the pages put them in as they are.
  """

  alias Lyn.Dev.SharedPages

  @components_repo "lynjsx/elixir-components"

  @studio_features ~w(
    overview.summary overview.env overview.cache
    routes.pages routes.endpoints routes.rpc routes.services routes.playground
    graph
    auth.impersonation auth.matrix auth.global auth.builtin
    db.tables db.sql db.migrations db.queue db.connections
    activity.live activity.schedules activity.mail
    ui.catalog ui.remote ui.crud ui.export ui.install
    profiler
    diagnostics diagnostics.files
  )

  @admin_features ~w(groups login devLogin rbac rbac.inspect docs csv.import csv.export)

  @doc "The sections of Studio this port has, as `tab.section`: all but Workflows and Traces, which need a part Lyn Elixir hasn't got."
  def studio_features, do: @studio_features

  @doc "Every feature of the Admin Console."
  def admin_features, do: @admin_features

  @doc "The repository of components that the Online Explorer shows first."
  def components_repo, do: @components_repo

  def framework(project \\ nil) do
    %{
      "name" => "Lyn Elixir",
      "id" => "lyn-elixir",
      "lang" => "elixir",
      "version" => Lyn.version(),
      "fileExt" => "." <> if(project, do: project.extension, else: "lynx"),
      "runtime" => "Elixir",
      "runtimeVersion" => System.version(),
      "componentsRepo" => @components_repo,
      "keywords" => ~w(lynx elixir mix def defp defmodule do end fn alias import when rescue cond with unless nil and or not in raise)
    }
  end

  def studio_text do
    %{
      "envEmpty" => "No variables were loaded from the project's <code>.env</code> file",
      "cacheEmpty" => ~s|Nothing is cached. Keep a slow result with <code>Lyn.Cache.remember("key", 60, fn -&gt; ... end)</code>.|,
      "servicesEmpty" =>
        "No remote microservices registered. Call <code>Lyn.Service.Mesh.configure(\"shop\", %{\"billing\" =&gt; \"http://.../_lyn/rpc\"})</code>" <>
          " in <code>app/boot.exs</code>.",
      "rpcPlaceholder" => "Server function name (e.g. App.Ui.Pages.Todos.save)",
      "middlewareEmpty" =>
        "No global middlewares. Name them under <code>\"middleware\"</code> in lyn.json, or call <code>Lyn.Http.App.use_middleware(app, MyApp.RequestId)</code>.",
      "accountsEmpty" =>
        "No accounts discovered. Connect a database with a <code>users</code> table, or call" <>
          " <code>Lyn.Auth.configure(impersonatable_accounts: fn limit -&gt; [...] end)</code> in <code>app/boot.exs</code>.",
      "dbNotConnected" =>
        "No database connected. Call <code>Lyn.Db.connect(\"sqlite:database/app.sqlite\")</code> in <code>app/boot.exs</code>," <>
          " or name the file under <code>\"database\"</code> in lyn.json.",
      "queueEmpty" => "No active or delayed jobs in queue. Dispatch jobs with <code>Lyn.Queue.dispatch(\"job_name\", %{...})</code>.",
      "queueProgressEmpty" => "No tracked progress yet. Call <code>Lyn.Queue.Job.progress(job, percent, message)</code> inside a job handler.",
      "liveEmpty" =>
        "No channels. Pages may follow one after <code>Lyn.Live.channel(\"orders\", fn user -&gt; user != nil end)</code> in <code>app/boot.exs</code>.",
      "liveEventsEmpty" => "No events yet. The app sends one with <code>Lyn.Live.publish(\"orders\", %{\"id\" =&gt; 1})</code>.",
      "schedulesEmpty" =>
        "No scheduled tasks. Add one with <code>Lyn.Schedule.call(fn -&gt; clean_up() end, \"clean-up\", &amp;Lyn.Schedule.Task.daily_at(&amp;1, \"03:00\"))</code>" <>
          " in <code>app/boot.exs</code>.",
      "schedulesNote" =>
        "Due tasks run while <code>lynx schedule:work</code> runs, or when cron calls <code>lynx schedule:run</code> every minute." <>
          " The dev server doesn't start them. Times are in UTC.",
      "mailEmpty" =>
        "No mail yet. Mail sent with <code>Lyn.Mail.Mailer.send(message)</code> shows here; queued mail does once <code>lynx queue:work</code> has sent it.",
      "crudAuthLabel" => "Protect with <code>@auth</code>",
      "bundlePlaceholder" => ~S|{"schema":"lyn-ui/v1","name":"MyCard","source":"def MyCard(title) do\n  <h2>{title}</h2>\nend"}|
    }
  end

  def admin_text do
    %{
      "emptyTitle" => "Quickstart — Mark Endpoints &amp; Functions with @admin",
      "emptyIntro" =>
        "No admin endpoints or functions were discovered yet. Put <code>@admin group: ...</code> above any <code>@route</code> endpoint, server function" <>
          " or plain function in a <code>.lynx</code> or <code>.lex</code> file (or create routes under <code>/api/admin/*</code>):",
      "emptyCode" => """
      # ui/api/admin.lynx
      @admin group: "Users", type: :table, title: "All Users"
      @route "/api/admin/users"
      def list_admin_users(search :: string \\\\ "") do
        rows = db("users") |> Query.where("name", "LIKE", "%\#{search}%") |> Query.get()
        %{"items" => Enum.map(rows, &Map.take(&1, ["id", "name", "email", "role"]))}
      end

      @admin group: "Users", type: :import, title: "Import Users CSV", columns: ["name", "email", "role"]
      @route "/api/admin/users/import", method: :post
      def import_admin_users(file :: UploadedFile, dry_run :: bool \\\\ false) do
        [_header | lines] = file |> UploadedFile.contents() |> String.split("\\n", trim: true)
        %{"rows" => length(lines), "saved" => not dry_run}
      end
      """,
      "discoveryAttribute" => "@admin",
      "discoveryRegistered" => "Admin.register()",
      # {name} as it is; {nameJson}, {iconJson}, {descriptionJson} as JSON strings; {order}, {nextOrder} numbers;
      # {slug} the group's address and {slugIdent} the same as part of a name
      "groupSnippet" => """
      # app/boot.exs — Tab configuration for "{name}"
      Lyn.Admin.group({nameJson}, icon: {iconJson}, order: {order}, description: {descriptionJson})

      # Add another endpoint or admin-only function to this tab, in a .lynx file:
      @admin group: {nameJson}, type: :table, title: "New Panel", order: {nextOrder}
      @route "/api/admin/{slug}/example"
      def example_{slugIdent}(), do: %{"items" => []}
      """,
      "permissionAttr" => "@permission",
      "rbacDbWarn" =>
        "<strong>Database not connected:</strong> Discovered Permission Objects from the project's <code>.lynx</code> and <code>.lex</code> files are shown read-only." <>
          " Connect a database with <code>Lyn.Db.connect/1</code>, or <code>\"database\"</code> in lyn.json, to create Roles and User Groups.",
      "rbacNoPermissions" =>
        "No permission objects match. Add <code>&lt;div permission=\"key\"&gt;</code> or <code>is_allowed(\"key\")</code> in a component," <>
          " <code>@permission \"key\"</code> above a function, or define a custom permission object in the Permission Objects tab."
    }
  end

  @doc "The Admin Console's Docs tab: sections of HTML, with tokens that the page fills in."
  def admin_docs, do: "admin-docs.json" |> SharedPages.priv!() |> File.read!() |> JSON.decode!()
end
