defmodule Bylaw.Credo.Check.PhoenixLiveView.DeleteOffersWayBack do
  @moduledoc """
  A LiveView `handle_event/3` clause that removes a record must offer Undo or belong
  to a view that asks first.

  ## Examples

  Avoid:

        def handle_event("delete", _params, socket) do
          {:noreply, put_flash(socket, :info, "Zone deleted.")}
        end

  Prefer:

        def handle_event("delete", _params, socket) do
          socket =
            socket
            |> put_flash(:info, "Zone deleted.")
            |> put_flash(:undo, zone.id)

          {:noreply, socket}
        end

  A step with no way back makes people afraid to try it. Undo lets them recover after
  the fact; a confirm step (the `:confirm_component`) lets them stop before it.

  The check judges only event names matched by the `:events` patterns. It cannot tell
  an unsaved form edit from a saved removal, so exclude form-row events by name in the
  patterns (for example with a negative lookahead). It looks for the Undo flash inside
  the clause itself, not in private functions the clause calls.

  The confirm component counts as rendered when the module calls its function or
  renders `<.function_name` or `<Alias.function_name` in a `~H` template. The function
  name is the module's last segment in snake case (`DeleteConfirm` -> `delete_confirm`).

  ## Options

    * `:events` - list of regexes for event names held to the rule. Defaults to `[]`,
      so the check does nothing until configured.
    * `:undo_flash_key` - the flash key that offers Undo. Defaults to `:undo`.
    * `:confirm_component` - the function component module that asks first. Defaults
      to `nil` (no confirm component counts).

  ## Usage

  ```elixir
  {Bylaw.Credo.Check.PhoenixLiveView.DeleteOffersWayBack,
   [
     events: [~r/^delete/, ~r/^remove_(?!range$)/],
     undo_flash_key: :undo,
     confirm_component: MyAppWeb.Components.DeleteConfirm
   ]}
  ```
  """

  use Credo.Check,
    base_priority: :higher,
    category: :warning,
    tags: [:web],
    param_defaults: [events: [], undo_flash_key: :undo, confirm_component: nil],
    explanations: [
      check: @moduledoc,
      params: [
        events: "Regexes for event names held to the rule.",
        undo_flash_key: "The flash key that offers Undo.",
        confirm_component: "The function component module that asks first."
      ]
    ]

  @type params :: [
          events: list(Regex.t()),
          undo_flash_key: atom(),
          confirm_component: module() | nil
        ]

  @doc false
  @impl Credo.Check
  def run(%Credo.SourceFile{} = source_file, params \\ []) do
    rule = %{
      events: Params.get(params, :events, __MODULE__),
      key: Params.get(params, :undo_flash_key, __MODULE__),
      confirm: Params.get(params, :confirm_component, __MODULE__),
      issue_meta: IssueMeta.for(source_file, params)
    }

    case Credo.SourceFile.ast(source_file) do
      {:ok, ast} -> check_modules(ast, rule)
      ast when is_tuple(ast) -> check_modules(ast, rule)
      _parse_error -> []
    end
  end

  defp check_modules(_ast, %{events: []}), do: []

  defp check_modules(ast, rule) do
    ast
    |> modules()
    |> Enum.reject(fn {_module, body} -> confirms?(body, rule.confirm) end)
    |> Enum.flat_map(&module_issues(&1, rule))
  end

  defp module_issues({module, body}, rule) do
    body
    |> event_clauses()
    |> Enum.filter(&without_way_back?(&1, rule))
    |> Enum.map(fn {name, meta, _clause} -> issue(rule, module, name, meta) end)
  end

  defp without_way_back?({name, _meta, clause}, rule) do
    Enum.any?(rule.events, &Regex.match?(&1, name)) and not puts_undo?(clause, rule.key)
  end

  defp modules(ast) do
    {_walked, bodies} =
      Macro.prewalk(ast, [], fn
        {:defmodule, _meta, [name, [do: body]]} = node, acc ->
          {node, [{Macro.to_string(name), body} | acc]}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(bodies)
  end

  defp event_clauses(body) do
    {_walked, clauses} =
      Macro.prewalk(body, [], fn
        {:defmodule, _meta, _args}, acc ->
          {nil, acc}

        {:def, meta, [head | _rest]} = node, acc ->
          {node, add_event_clause(acc, head, meta, node)}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(clauses)
  end

  defp add_event_clause(acc, {:when, _when_meta, [head | _guards]}, meta, node),
    do: add_event_clause(acc, head, meta, node)

  defp add_event_clause(acc, {:handle_event, _head_meta, [name | _args]}, meta, node)
       when is_binary(name),
       do: [{name, meta, node} | acc]

  defp add_event_clause(acc, _head, _meta, _node), do: acc

  defp puts_undo?(clause, key) do
    found?(clause, fn
      {:put_flash, _meta, [_socket, ^key, _token]} -> true
      {:put_flash, _meta, [^key, _token]} -> true
      {{:., _dot_meta, [_mod, :put_flash]}, _meta, [_socket, ^key, _token]} -> true
      {{:., _dot_meta, [_mod, :put_flash]}, _meta, [^key, _token]} -> true
      _node -> false
    end)
  end

  defp confirms?(_body, nil), do: false

  defp confirms?(body, confirm) do
    segments = Module.split(confirm)
    alias_name = List.last(segments)
    snake_name = Macro.underscore(alias_name)
    fun = String.to_atom(snake_name)
    tags = ["<.#{fun}", "<#{alias_name}.#{fun}", "<#{inspect(confirm)}.#{fun}"]
    found?(body, &renders_confirm?(&1, fun, tags))
  end

  defp renders_confirm?({:sigil_H, _meta, [{:<<>>, _str_meta, parts}, _mods]}, _fun, tags),
    do: Enum.any?(parts, &(is_binary(&1) and String.contains?(&1, tags)))

  defp renders_confirm?({fun, _meta, args}, fun, _tags) when is_list(args), do: true
  defp renders_confirm?({{:., _dot_meta, [_mod, fun]}, _meta, _args}, fun, _tags), do: true
  defp renders_confirm?(_node, _fun, _tags), do: false

  defp found?(ast, match?) do
    {_walked, found} =
      Macro.prewalk(ast, false, fn
        node, true -> {node, true}
        node, false -> {node, match?.(node)}
      end)

    found
  end

  defp issue(rule, module, name, meta) do
    ask_first =
      case rule.confirm do
        nil -> "ask first with a confirm step"
        component -> "render `#{inspect(component)}` so the view asks first"
      end

    format_issue(rule.issue_meta,
      message:
        "R16: #{module} event #{inspect(name)} removes a record with no way back. " <>
          "Offer Undo with `put_flash(socket, #{inspect(rule.key)}, token)`, or #{ask_first}.",
      trigger: name,
      line_no: meta[:line] || 0
    )
  end
end
