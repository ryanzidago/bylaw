defmodule Bylaw.Credo.Check.Testing.NoStreamDataFilter do
  @moduledoc """
  Avoid filtering StreamData generators.

  ## Examples

  Avoid:

        check all name <- string(:alphanumeric), name != "" do
          assert Slug.from(name) != ""
        end

        check all count <- filter(integer(), &(&1 > 0)) do
          assert Cart.add(count).count == count
        end

  Prefer:

        check all name <- string(:alphanumeric, min_length: 1) do
          assert Slug.from(name) != ""
        end

        check all count <- positive_integer() do
          assert Cart.add(count).count == count
        end

  Principle: "build valid values, never discard invalid ones".

  A filter throws generated values away and retries. When the filter rejects
  too many values in a row, StreamData raises `StreamData.FilterTooNarrowError`
  and the property fails at random, depending on the seed. Generate only valid
  values instead, with options such as `min_length` or `max_length`, or with
  `map/2`, `bind/2`, `one_of/1`, `member_of/1` and `uniq_list_of/2`.

  The check reports, in `:included_paths` (by default `*_test.exs` files and
  `test/support/`):

  - `StreamData.filter/2,3` and `StreamData.bind_filter/2,3`, with aliases
    resolved;
  - `filter` and `bind_filter` called without a module in a file that imports
    `StreamData` or uses `ExUnitProperties`, which imports it;
  - a filter clause in `check all` or `gen all`: any clause that is neither a
    generator clause (`x <- generator`), a binding clause (`y = x + 1`) nor
    the options keyword list.

  ## Options

  Configure options in `.credo.exs` with the check tuple:

  ```elixir
  %{
    configs: [
      %{
        name: "default",
        checks: [
          {Bylaw.Credo.Check.Testing.NoStreamDataFilter,
           [
             included_paths: [~r"_test\\.exs$", "test/support/"],
             excluded_paths: []
           ]}
        ]
      }
    ]
  }
  ```

  - `:included_paths` - Path substrings or regexes of the files to check.
    Defaults to `[~r"_test\\.exs$", "test/support/"]`.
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
          {Bylaw.Credo.Check.Testing.NoStreamDataFilter, []}
        ]
      }
    ]
  }
  ```
  """

  use Credo.Check,
    base_priority: :higher,
    category: :warning,
    tags: [:testing],
    param_defaults: [
      included_paths: [~r"_test\.exs$", "test/support/"],
      excluded_paths: []
    ],
    explanations: [
      check: @moduledoc,
      params: [
        included_paths: "Path substrings or regexes of the files to check.",
        excluded_paths: "Path substrings or regexes of files to skip."
      ]
    ]

  alias Bylaw.Credo.RemoteCalls

  @filters [:filter, :bind_filter]
  @importers ["StreamData", "ExUnitProperties"]

  @doc false
  @impl Credo.Check
  def run(%Credo.SourceFile{} = source_file, params \\ []) do
    included_paths = Params.get(params, :included_paths, __MODULE__)
    excluded_paths = Params.get(params, :excluded_paths, __MODULE__)

    if RemoteCalls.matches_path?(source_file.filename, included_paths) and
         not RemoteCalls.matches_path?(source_file.filename, excluded_paths) do
      issue_meta = IssueMeta.for(source_file, params)
      ast = Credo.SourceFile.ast(source_file)
      aliases = RemoteCalls.aliases(ast)
      imported? = imports_stream_data?(ast, aliases)

      ast
      |> Macro.prewalk([], fn node, acc -> {node, filters(node, aliases, imported?) ++ acc} end)
      |> elem(1)
      |> Enum.sort()
      |> Enum.map(fn {line, trigger} -> issue_for(issue_meta, line, trigger) end)
    else
      []
    end
  end

  defp imports_stream_data?(ast, aliases) do
    ast
    |> Macro.prewalk(false, fn node, acc -> {node, acc or importer?(node, aliases)} end)
    |> elem(1)
  end

  defp importer?({directive, _meta, [module_ast | _opts]}, aliases)
       when directive in [:import, :use],
       do: RemoteCalls.resolve(module_ast, aliases) in @importers

  defp importer?(_node, _aliases), do: false

  defp filters({{:., _dot_meta, [module_ast, function]}, meta, args}, aliases, _imported?)
       when function in @filters and is_list(args) do
    if RemoteCalls.resolve(module_ast, aliases) == "StreamData" do
      [{meta[:line] || 0, "StreamData.#{function}"}]
    else
      []
    end
  end

  defp filters({function, meta, args}, _aliases, true)
       when function in @filters and is_list(args) and length(args) in 1..3 do
    [{meta[:line] || 0, Atom.to_string(function)}]
  end

  defp filters({macro, _meta, [{:all, _all_meta, clauses} | _rest]}, _aliases, _imported?)
       when macro in [:check, :gen] and is_list(clauses) do
    for clause <- clauses, filter_clause?(clause) do
      {clause_line(clause), "#{macro} all filter clause"}
    end
  end

  defp filters(_node, _aliases, _imported?), do: []

  defp filter_clause?({:<-, _meta, [_pattern, _generator]}), do: false
  defp filter_clause?({:=, _meta, [_pattern, _value]}), do: false
  defp filter_clause?(clause) when is_list(clause), do: not Keyword.keyword?(clause)
  defp filter_clause?(_clause), do: true

  defp clause_line({_form, meta, _args}) when is_list(meta), do: meta[:line] || 0
  defp clause_line(_clause), do: 0

  defp issue_for(issue_meta, line_no, trigger) do
    format_issue(
      issue_meta,
      message:
        "Avoid `#{trigger}` on StreamData generators - a filter that rejects too many " <>
          "values raises StreamData.FilterTooNarrowError and makes properties flaky. " <>
          "Build only valid values instead, with options such as `min_length`, " <>
          "or with `map/2`, `bind/2`, `one_of/1` or `member_of/1`.",
      trigger: trigger,
      line_no: line_no
    )
  end
end
