defmodule Bylaw.Credo.Check.Ecto.RequireSessionSettingBeforeDataChanges do
  @moduledoc """
  Require a migration to run a session setting before it changes rows in
  configured tables.

  ## Examples

  Avoid:

      def up do
        execute "UPDATE audited.accounts SET status = 'active'"
      end

  Prefer:

      def up do
        execute "SET LOCAL audit.override_mode = 'ignore'"
        execute "UPDATE audited.accounts SET status = 'active'"
      end

  Some tables carry triggers that read a session setting, for example an
  audit or history trigger that refuses writes without an acting user. A
  migration that changes their rows without first setting what the trigger
  expects passes on an empty database and fails on every database with rows.

  The check looks at files that `use Ecto.Migration`. Inside each `up`,
  `down` and `change`, it reports:

  - literal SQL passed to `execute/1,2` (heredocs and interpolated module
    attributes holding literal strings included) that runs
    `UPDATE`, `INSERT INTO` or `DELETE FROM` on a configured table;
  - `repo().update_all/insert_all/delete_all` and `Repo.update_all/insert_all/delete_all`
    whose first argument is a literal table name and whose `prefix:` option
    names a configured schema;

  when no earlier `execute` in the same function, or earlier text in the same
  SQL, matches `:required_statement`, and no earlier call in the same function
  is one of `:equivalent_calls` (for example a library function that switches
  the trigger off or sets its mode).

  Known limitations: it reads only schema-qualified table names in SQL, does
  not follow helper functions or dynamic SQL, ignores dollar-quoted function
  bodies, and treats `execute(up, down)` arguments in source order. An
  equivalent call counts for every table, whatever its arguments.

  ## Options

  Pass `:schemas` (every table in them) and/or `:tables` (`"schema.table"`,
  or `{"schema.table", version}` for a table whose trigger was added by the
  migration with that version, so earlier migrations are not reported),
  plus the `:required_statement` regex and any `:equivalent_calls`
  (`{Module, :function}`). With neither `:schemas` nor `:tables`
  the check reports nothing.

  ## Usage

  ```elixir
  {Bylaw.Credo.Check.Ecto.RequireSessionSettingBeforeDataChanges,
   [
     tables: ["foodservice.location_profiles"],
     required_statement: ~r/SET\\s+LOCAL\\s+hydronite\\.override_mode\\s*=\\s*'ignore'/i,
     equivalent_calls: [{Hydronite.Migrations, :drop_trigger}]
   ]}
  ```
  """

  use Credo.Check,
    base_priority: :high,
    category: :warning,
    tags: [:database],
    param_defaults: [
      schemas: [],
      tables: [],
      required_statement: ~r/\A\s*SET\s+LOCAL\b/i,
      equivalent_calls: [],
      ignore_migrations_before: nil,
      excluded_paths: []
    ],
    explanations: [
      check: @moduledoc,
      params: [
        schemas: "Schemas whose tables need the setting before their rows change.",
        tables:
          "`\"schema.table\"` names, or `{name, version}` from a migration version on, that need the setting before their rows change.",
        required_statement: "Regex the earlier `execute` SQL must match.",
        equivalent_calls: "`{Module, :function}` calls that count as the setting.",
        ignore_migrations_before:
          "Skip migrations whose file name starts with a smaller integer version.",
        excluded_paths: "Path substrings or regexes of files to skip."
      ]
    ]

  alias Bylaw.Credo.RemoteCalls

  @functions [:up, :down, :change]
  @repo_mutations [:update_all, :insert_all, :delete_all]
  @data_change ~r/\b(UPDATE|INSERT\s+INTO|DELETE\s+FROM)\s+(?:ONLY\s+)?("?[\w$]+"?\s*\.\s*"?[\w$]+"?)/i
  @dollar_quoted ~r/(\$[A-Za-z_]*\$).*?\1/s

  @doc false
  @impl Credo.Check
  def run(%Credo.SourceFile{} = source_file, params \\ []) do
    params =
      params
      |> Params.get(__MODULE__)
      |> Map.new()
      |> Map.put(:version, migration_version(source_file.filename))

    ast = Credo.SourceFile.ast(source_file)

    if skip_file?(source_file.filename, params) or not migration?(ast) or
         (params.schemas == [] and params.tables == []) do
      []
    else
      issue_meta = IssueMeta.for(source_file, [])
      attributes = literal_attributes(ast)

      ast
      |> function_bodies()
      |> Enum.flat_map(&body_issues(&1, attributes, params, issue_meta))
      |> Enum.sort_by(& &1.line_no)
    end
  end

  defp skip_file?(filename, params) do
    RemoteCalls.matches_path?(filename, params.excluded_paths) or
      before_cut_off?(filename, params.ignore_migrations_before)
  end

  defp before_cut_off?(_filename, nil), do: false

  defp before_cut_off?(filename, cut_off) do
    case migration_version(filename) do
      nil -> false
      version -> version < cut_off
    end
  end

  defp migration_version(filename) do
    basename = Path.basename(filename)

    case Integer.parse(basename) do
      {version, _rest} -> version
      :error -> nil
    end
  end

  defp migration?(ast) do
    {_ast, found?} =
      Macro.prewalk(ast, false, fn
        {:use, _meta, [{:__aliases__, _alias_meta, [:Ecto, :Migration]} | _opts]} = node, _acc ->
          {node, true}

        node, acc ->
          {node, acc}
      end)

    found?
  end

  defp literal_attributes(ast) do
    {_ast, attributes} =
      Macro.prewalk(ast, %{}, fn
        {:@, _meta, [{name, _name_meta, [value]}]} = node, acc when is_binary(value) ->
          {node, Map.put(acc, name, value)}

        node, acc ->
          {node, acc}
      end)

    attributes
  end

  defp function_bodies(ast) do
    {_ast, bodies} =
      Macro.prewalk(ast, [], fn
        {:def, _meta, [{name, _name_meta, args}, [do: body]]} = node, acc
        when name in @functions and args in [nil, []] ->
          {node, [body | acc]}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(bodies)
  end

  defp body_issues(body, attributes, params, issue_meta) do
    {_ast, {_set?, issues}} =
      Macro.prewalk(body, {false, []}, fn node, {set?, issues} ->
        {set?, found} = node_findings(node, set?, attributes, params)
        {node, {set?, Enum.map(found, &issue(issue_meta, &1, params)) ++ issues}}
      end)

    issues
  end

  defp node_findings({:execute, meta, args}, set?, attributes, params) when is_list(args) do
    Enum.reduce(args, {set?, []}, fn arg, {set?, found} ->
      case literal_sql(arg, attributes) do
        nil ->
          {set?, found}

        sql ->
          {set_after?, new} = sql_findings(sql, set?, params)
          {set_after?, Enum.map(new, &{meta, &1}) ++ found}
      end
    end)
  end

  defp node_findings(
         {{:., _dot, [receiver, operation]}, meta, [table | rest]},
         set?,
         _attributes,
         params
       )
       when operation in @repo_mutations and is_binary(table) do
    with true <- repo?(receiver),
         schema when is_binary(schema) <- prefix(rest),
         true <- configured?(schema, table, params),
         false <- set? do
      {set?, [{meta, "#{operation} #{schema}.#{table}"}]}
    else
      _other -> {set?, []}
    end
  end

  defp node_findings(
         {{:., _dot, [{:__aliases__, _alias_meta, aliases}, function]}, _meta, _args},
         set?,
         _attributes,
         params
       ) do
    module = Module.concat(aliases)
    {set? or {module, function} in params.equivalent_calls, []}
  end

  defp node_findings(_node, set?, _attributes, _params), do: {set?, []}

  defp repo?({:repo, _meta, args}) when args in [nil, []], do: true
  defp repo?({:__aliases__, _meta, aliases}), do: List.last(aliases) == :Repo
  defp repo?(_receiver), do: false

  defp prefix(args) do
    Enum.find_value(args, fn
      opts when is_list(opts) ->
        case Keyword.get(opts, :prefix) do
          prefix when is_binary(prefix) -> prefix
          prefix when is_atom(prefix) and not is_nil(prefix) -> Atom.to_string(prefix)
          _other -> nil
        end

      _other ->
        nil
    end)
  end

  defp literal_sql(sql, _attributes) when is_binary(sql), do: sql

  defp literal_sql({:<<>>, _meta, parts}, attributes) do
    Enum.reduce_while(parts, "", fn
      part, acc when is_binary(part) ->
        {:cont, acc <> part}

      {:"::", _meta,
       [
         {{:., _dot_meta, [Kernel, :to_string]}, _call_meta,
          [{:@, _attribute_meta, [{name, _name_meta, _context}]}]},
         _type
       ]},
      acc ->
        case Map.fetch(attributes, name) do
          {:ok, value} -> {:cont, acc <> value}
          :error -> {:cont, acc <> "?"}
        end

      _dynamic, acc ->
        {:cont, acc <> "?"}
    end)
  end

  defp literal_sql({:sigil_S, _meta, [{:<<>>, _string_meta, [sql]}, _modifiers]}, _attributes)
       when is_binary(sql),
       do: sql

  defp literal_sql(_dynamic, _attributes), do: nil

  defp sql_findings(sql, set?, params) do
    sql = Regex.replace(@dollar_quoted, sql, "")
    set_at = first_index(params.required_statement, sql)

    found =
      @data_change
      |> Regex.scan(sql, return: :index)
      |> Enum.flat_map(fn [{start, _length}, verb, target] ->
        verb = normalise_space(binary_part(sql, elem(verb, 0), elem(verb, 1)))
        target = binary_part(sql, elem(target, 0), elem(target, 1))
        bare_target = String.replace(target, ~r/[\s"]/, "")
        [schema, table] = String.split(bare_target, ".")

        covered? = set? or (set_at != nil and set_at < start)

        if configured?(schema, table, params) and not covered? do
          ["#{String.upcase(verb)} #{schema}.#{table}"]
        else
          []
        end
      end)

    {set? or set_at != nil, found}
  end

  defp first_index(regex, sql) do
    case Regex.run(regex, sql, return: :index) do
      [{start, _length} | _rest] -> start
      nil -> nil
    end
  end

  defp normalise_space(text), do: String.replace(text, ~r/\s+/, " ")

  defp configured?(schema, table, params) do
    schema = String.downcase(schema)
    table = String.downcase(table)

    name = "#{schema}.#{table}"

    schema in Enum.map(params.schemas, &to_string/1) or
      Enum.any?(params.tables, &table_matches?(&1, name, params.version))
  end

  defp table_matches?({configured, from_version}, name, version) do
    to_string(configured) == name and (version == nil or version >= from_version)
  end

  defp table_matches?(configured, name, _version), do: to_string(configured) == name

  defp issue(issue_meta, {meta, trigger}, params) do
    format_issue(issue_meta,
      message:
        "Run `execute` with a statement matching #{inspect(params.required_statement)} " <>
          "earlier in this migration function, before `#{trigger}`; the table's triggers need " <>
          "that session setting to accept row changes.",
      trigger: trigger,
      line_no: meta[:line] || 0
    )
  end
end
