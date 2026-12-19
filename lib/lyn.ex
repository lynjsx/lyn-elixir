defmodule Lyn do
  @moduledoc """
  Top-level Lyn Elixir facade: compile `.lynx` components, render islands/pages,
  and create standalone or Plug-mounted full-stack apps.
  """

  alias Lyn.Compiler.FileCompiler
  alias Lyn.Http.App
  alias Lyn.Project
  alias Lyn.Runtime.{ComponentRegistry, PageRenderer}

  @version "0.1.1"

  def version, do: @version

  def compile_source(source, opts \\ []), do: FileCompiler.compile_source(source, opts)
  def compile_and_load!(source, opts \\ []), do: FileCompiler.compile_and_load!(source, opts)

  def compile_file(path, opts \\ []) do
    FileCompiler.compile_source(File.read!(path), Keyword.put_new(opts, :file, path))
  end

  def render(component_name, props \\ %{}, children \\ nil) do
    ComponentRegistry.render(to_string(component_name), props, children) |> to_string()
  end

  def render_page(component_name, props \\ %{}, opts \\ []) do
    PageRenderer.render_document(to_string(component_name), props, opts)
  end

  def app(path_or_project, opts \\ []) do
    proj =
      case path_or_project do
        %Project{} = p -> p
        p when is_binary(p) -> if String.ends_with?(p, "lyn.json"), do: Project.from_config(p), else: Project.from_dir(p)
      end

    App.new(proj, opts)
  end
end
