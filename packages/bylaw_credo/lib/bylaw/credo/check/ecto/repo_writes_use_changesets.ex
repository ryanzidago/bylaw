defmodule Bylaw.Credo.Check.Ecto.RepoWritesUseChangesets do
  @moduledoc """
  Pass a changeset built by the schema's changeset function to `Repo.insert`,
  `Repo.update` and `Repo.insert_or_update`, not a bare struct literal or an
  `Ecto.Changeset.change/1,2` result.

  ## Examples

  Avoid:

        Repo.insert(%Location{name: name, organization_id: organization_id})

        location
        |> Ecto.Changeset.change(name: name)
        |> Repo.update()

  Prefer:

        %Location{}
        |> Location.changeset(%{name: name, organization_id: organization_id})
        |> Repo.insert()

  A bare struct or a `change/1,2` changeset declares no
  `unique_constraint/3`, `foreign_key_constraint/3` or `check_constraint/3`.
  When the database rejects such a write, Ecto raises
  `Ecto.ConstraintError` instead of returning `{:error, changeset}`, so a
  duplicate name or a missing parent becomes a crash (an HTTP 500) instead of
  a validation error. Checks that compare a schema's changeset functions with
  its database constraints cannot see writes that skip the changeset.

  The check reports the first argument of a direct call and the value piped
  into the call. It does not follow variables, so
  `changeset = change(struct); Repo.update(changeset)` is not reported.
  `insert_all/3` and `update_all/3` are out of scope.

  ## Options

  - `:repo_modules` - Repo modules whose calls are reported. When empty, any
    module whose last segment is `Repo` is treated as a repo. Defaults to `[]`.
  - `:allowed_schemas` - Struct modules whose bare literals may be inserted,
    for tables without unique, foreign-key or check constraints. Defaults to
    `[]`.
  - `:included_paths` - Path substrings or regexes of the files to check.
    Defaults to `["lib/"]`, so tests and seeds may insert bare structs.
  - `:excluded_paths` - Path substrings or regexes of files to skip, even
    inside `:included_paths`. Defaults to `[]`.

  ## Usage

  Add this check to Credo's `checks:` list in `.credo.exs`:

  ```elixir
  %{
    configs: [
      %{
        name: "default",
        checks: [
          {Bylaw.Credo.Check.Ecto.RepoWritesUseChangesets,
           [repo_modules: [MyApp.Repo], allowed_schemas: [MyApp.AuditEvent]]}
        ]
      }
    ]
  }
  ```
  """

  use Credo.Check,
    base_priority: :high,
    category: :warning,
    tags: [:database],
    param_defaults: [
      repo_modules: [],
      allowed_schemas: [],
      included_paths: ["lib/"],
      excluded_paths: []
    ],
    explanations: [
      check: @moduledoc,
      params: [
        repo_modules:
          "Repo modules to report. When empty, any module whose last segment is Repo is treated as a repo.",
        allowed_schemas: "Struct modules whose bare literals may be inserted.",
        included_paths: "Path substrings or regexes of the files to check.",
        excluded_paths: "Path substrings or regexes of files to skip."
      ]
    ]

  alias Bylaw.Credo.RemoteCalls

  @write_functions [:insert, :insert!, :update, :update!, :insert_or_update, :insert_or_update!]

  @doc false
  @impl Credo.Check
  def run(%SourceFile{} = source_file, params \\ []) do
    included_paths = Params.get(params, :included_paths, __MODULE__)
    excluded_paths = Params.get(params, :excluded_paths, __MODULE__)

    if RemoteCalls.matches_path?(source_file.filename, included_paths) and
         not RemoteCalls.matches_path?(source_file.filename, excluded_paths) do
      issues(source_file, params)
    else
      []
    end
  end

  defp issues(source_file, params) do
    issue_meta = IssueMeta.for(source_file, params)
    ast = SourceFile.ast(source_file)

    context = %{
      aliases: RemoteCalls.aliases(ast),
      imports_changeset?: imports_changeset?(ast),
      repos: module_names(Params.get(params, :repo_modules, __MODULE__)),
      allowed: module_names(Params.get(params, :allowed_schemas, __MODULE__))
    }

    ast
    |> Macro.prewalk([], fn node, acc -> {node, findings(node, context) ++ acc} end)
    |> elem(1)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(fn {line, trigger, kind} -> issue_for(issue_meta, line, trigger, kind) end)
  end

  defp imports_changeset?(ast) do
    ast
    |> Macro.prewalk(false, fn
      {:import, _meta, [{:__aliases__, _alias_meta, [:Ecto, :Changeset]} | _opts]} = node, _acc ->
        {node, true}

      node, acc ->
        {node, acc}
    end)
    |> elem(1)
  end

  defp module_names(modules), do: Enum.map(modules, &RemoteCalls.module_name/1)

  defp findings(
         {:|>, _meta, [value, {{:., _dot, [_module, _function]}, _call, _args} = call]},
         context
       ) do
    case write_call(call, context) do
      {line, trigger} -> finding(value, line, trigger, context)
      nil -> []
    end
  end

  defp findings({{:., _dot, [_module, _function]}, _call, [value | _rest]} = call, context) do
    case write_call(call, context) do
      {line, trigger} -> finding(value, line, trigger, context)
      nil -> []
    end
  end

  defp findings(_node, _context), do: []

  defp write_call({{:., meta, [module_ast, function]}, _call_meta, _args}, context)
       when function in @write_functions do
    module = RemoteCalls.resolve(module_ast, context.aliases)

    if repo?(module, context) do
      {Keyword.get(meta, :line, 0), "#{module}.#{function}"}
    end
  end

  defp write_call(_call, _context), do: nil

  defp repo?(nil, _context), do: false
  defp repo?(module, %{repos: []}), do: module == "Repo" or String.ends_with?(module, ".Repo")
  defp repo?(module, %{repos: repos}), do: module in repos

  defp finding(value, line, trigger, context) do
    case kind(value, context) do
      nil -> []
      kind -> [{line, trigger, kind}]
    end
  end

  defp kind({:%, _meta, [module_ast, {:%{}, _map_meta, _fields}]}, context) do
    module = RemoteCalls.resolve(module_ast, context.aliases)

    if module not in context.allowed do
      {:struct, module || "struct"}
    end
  end

  defp kind({:|>, _meta, [_value, call]}, context), do: change_call(call, context)
  defp kind(value, context), do: change_call(value, context)

  defp change_call({{:., _dot, [module_ast, :change]}, _meta, _args}, context) do
    if RemoteCalls.resolve(module_ast, context.aliases) == "Ecto.Changeset" do
      :change
    end
  end

  defp change_call({:change, _meta, args}, %{imports_changeset?: true}) when is_list(args),
    do: :change

  defp change_call(_value, _context), do: nil

  defp issue_for(issue_meta, line_no, trigger, {:struct, module}) do
    format_issue(issue_meta,
      message:
        "`#{trigger}` writes a bare `%#{module}{}` struct. Build it with the schema's changeset " <>
          "function so database constraint errors become changeset errors instead of raising.",
      trigger: trigger,
      line_no: line_no
    )
  end

  defp issue_for(issue_meta, line_no, trigger, :change) do
    format_issue(issue_meta,
      message:
        "`#{trigger}` writes an `Ecto.Changeset.change` result. Use the schema's changeset " <>
          "function so database constraint errors become changeset errors instead of raising.",
      trigger: trigger,
      line_no: line_no
    )
  end
end
