defmodule Lyn.Dev.ErrorPage do
  @moduledoc """
  Ignition-style dark dev error page mapping compiled paths back to `.lynx` source lines
  (±8 line snippet, stack trace, SQL queries, redacted request headers).
  NEVER rendered in production (H-02).
  """

  alias Lyn.Db
  alias Lyn.Dev.Profiler
  alias Lyn.Http.{Request, Response}
  alias Lyn.Project
  alias Lyn.Runtime.Html

  def render(exception, stacktrace, %Request{} = req, project \\ nil) do
    class_name = inspect(exception.__struct__)
    message = Exception.message(exception)

    {file, line} = locate_source(exception, stacktrace, project)

    if Request.expects_json?(req) do
      Response.json(%{"error" => message, "exception" => class_name, "file" => file, "line" => line}, 500)
    else
      snippet_html = render_snippet(file, line)
      trace_html = render_trace(stacktrace, project)
      queries_html = render_queries(Db.query_log())
      headers_html = render_headers(Profiler.redact_headers(req.headers))

      html = """
      <!doctype html>
      <html lang="en">
      <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width,initial-scale=1">
      <title>#{Html.escape(class_name)} — Lyn Dev Error</title>
      <style>
        body{margin:0;background:#1a1b26;color:#e2e8f0;font:14px/1.6 ui-sans-serif,system-ui,sans-serif;padding:24px}
        .wrap{max-width:1040px;margin:0 auto}
        .head{background:#24283b;border-left:4px solid #f43f5e;padding:20px 24px;border-radius:6px;margin-bottom:18px}
        .badge{display:inline-block;background:rgba(244,63,94,.2);color:#fda4af;padding:2px 8px;border-radius:4px;font:600 12px ui-monospace,monospace}
        .studio{float:right;background:#4f5b93;color:#fff;text-decoration:none;padding:6px 12px;border-radius:4px;font-size:13px}
        h1{margin:8px 0 4px;font-size:20px;color:#fff}
        .loc{color:#94a3b8;font:13px ui-monospace,monospace}
        .card{background:#24283b;border:1px solid #334155;border-radius:6px;padding:16px 20px;margin-bottom:16px}
        .card h2{margin:0 0 10px;font-size:14px;text-transform:uppercase;letter-spacing:.05em;color:#94a3b8}
        pre{margin:0;overflow:auto;font:13px/1.55 ui-monospace,monospace}
        .ln{display:inline-block;width:44px;color:#64748b;user-select:none}
        .hl{background:rgba(244,63,94,.22);display:block;margin:0 -20px;padding:0 20px}
        table{width:100%;border-collapse:collapse;font:13px ui-monospace,monospace}
        th,td{text-align:left;padding:6px 8px;border-bottom:1px solid #334155}
      </style>
      </head>
      <body>
      <div class="wrap">
        <div class="head">
          <a class="studio" href="/_lyn/studio">Open Lyn Studio</a>
          <span class="badge">#{Html.escape(class_name)}</span>
          <h1>#{Html.escape(message)}</h1>
          <div class="loc">#{Html.escape(file || "unknown")}:#{line || 1} &middot; #{Html.escape(req.method)} #{Html.escape(req.uri)}</div>
        </div>
        #{snippet_html}
        <div class="card"><h2>Stack Trace</h2><pre>#{trace_html}</pre></div>
        #{queries_html}
        <div class="card"><h2>Request Headers (Redacted)</h2><table>#{headers_html}</table></div>
      </div>
      </body>
      </html>
      """

      Response.html(html, 500, %{"Cache-Control" => "no-store"})
    end
  end

  defp locate_source(%Lyn.Compiler.CompileError{file: f, line: l}, _trace, _proj), do: {f, l}

  defp locate_source(_ex, trace, project) do
    Enum.find_value(trace, {nil, 1}, fn {_m, _f, _a, loc} ->
      f = Keyword.get(loc, :file) |> to_string()
      l = Keyword.get(loc, :line, 1)

      mapped = if f != "" and project != nil, do: Project.source_of_compiled(project, f), else: nil

      cond do
        f == "" -> nil
        mapped != nil -> {mapped, l}
        String.ends_with?(f, ".lynx") -> {f, l}
        true -> nil
      end
    end)
    |> case do
      {nil, _} ->
        case List.first(trace) do
          {_, _, _, loc} -> {Keyword.get(loc, :file) |> to_string(), Keyword.get(loc, :line, 1)}
          _ -> {"unknown", 1}
        end

      found ->
        found
    end
  end

  defp render_snippet(nil, _line), do: ""

  defp render_snippet(file, line) do
    if File.regular?(file) do
      lines = file |> File.read!() |> String.split("\n")
      from = max(1, (line || 1) - 8)
      to = min(length(lines), (line || 1) + 8)

      body =
        from..to//1
        |> Enum.map_join("\n", fn ln ->
          text = Enum.at(lines, ln - 1, "")
          row = "<span class=\"ln\">#{ln}</span>#{Html.escape(text)}"
          if ln == line, do: "<span class=\"hl\">#{row}</span>", else: row
        end)

      "<div class=\"card\"><h2>Source (#{Html.escape(file)})</h2><pre>#{body}</pre></div>"
    else
      ""
    end
  end

  defp render_trace(trace, project) do
    trace
    |> Enum.take(20)
    |> Enum.map_join("\n", fn {m, f, a, loc} ->
      raw_f = Keyword.get(loc, :file) |> to_string()
      mapped = (project && raw_f != "" && Project.source_of_compiled(project, raw_f)) || raw_f
      ln = Keyword.get(loc, :line, 0)
      arity = if is_list(a), do: length(a), else: a
      Html.escape("#{inspect(m)}.#{f}/#{arity}  (#{mapped}:#{ln})")
    end)
  end

  defp render_queries([]), do: ""

  defp render_queries(qs) do
    rows =
      Enum.map_join(qs, "", fn q ->
        "<tr><td>#{Html.escape(q["sql"])}</td><td>#{q["durationMs"]} ms</td><td>#{q["rows"]}</td></tr>"
      end)

    "<div class=\"card\"><h2>SQL Queries (#{length(qs)})</h2><table><tr><th>SQL</th><th>Time</th><th>Rows</th></tr>#{rows}</table></div>"
  end

  defp render_headers(hdrs) do
    Enum.map_join(hdrs, "", fn {k, v} ->
      "<tr><th>#{Html.escape(k)}</th><td>#{Html.escape(v)}</td></tr>"
    end)
  end
end
