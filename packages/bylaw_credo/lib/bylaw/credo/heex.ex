defmodule Bylaw.Credo.Heex do
  @moduledoc false

  # Internal HEEx helpers for Bylaw Credo checks.
  #
  # This module owns the optional Phoenix LiveView tokenizer boundary. Checks
  # consume the normalized templates and tags from here instead of calling
  # Phoenix tokenizer modules directly.

  defmodule Template do
    @moduledoc false

    # A HEEx template extracted from a source file.

    @enforce_keys [:source, :line, :column]
    defstruct [:source, :line, :column]

    @type t :: %__MODULE__{
            source: String.t(),
            line: pos_integer(),
            column: pos_integer()
          }
  end

  defmodule Tag do
    @moduledoc false

    # A normalized HEEx tag.

    @enforce_keys [:type, :name, :attrs, :line, :column]
    defstruct [:type, :name, :attrs, :line, :column, :closing]

    @type attr :: %{
            name: String.t() | :root,
            value: term(),
            line: pos_integer() | nil,
            column: pos_integer() | nil
          }

    @type t :: %__MODULE__{
            type: atom(),
            name: String.t(),
            attrs: list(attr()),
            line: pos_integer(),
            column: pos_integer(),
            closing: atom() | nil
          }
  end

  defmodule Text do
    @moduledoc false

    # Normalized HEEx text content.

    @enforce_keys [:content]
    defstruct [:content, :line_end]

    @type t :: %__MODULE__{
            content: String.t(),
            line_end: pos_integer() | nil
          }
  end

  defmodule Expression do
    @moduledoc false

    # A normalized dynamic HEEx expression.

    @enforce_keys [:source, :line, :column]
    defstruct [:source, :line, :column]

    @type t :: %__MODULE__{
            source: String.t(),
            line: pos_integer(),
            column: pos_integer()
          }
  end

  defmodule CloseTag do
    @moduledoc false

    # A normalized HEEx closing tag.

    @enforce_keys [:name, :line, :column]
    defstruct [:name, :line, :column]

    @type t :: %__MODULE__{
            name: String.t(),
            line: pos_integer(),
            column: pos_integer()
          }
  end

  @type token :: Tag.t() | Text.t() | Expression.t() | CloseTag.t()

  @eex_expr [:start_expr, :expr, :end_expr, :middle_expr]
  @heex_extensions [".ex", ".exs"]
  @tokenizers [Phoenix.LiveView.TagEngine.Tokenizer, Phoenix.LiveView.Tokenizer]
  @html_engine Phoenix.LiveView.HTMLEngine

  # Returns whether a compatible Phoenix LiveView tokenizer is available.
  @doc false
  @spec available?() :: boolean()
  def available? do
    not is_nil(tokenizer_module()) and Code.ensure_loaded?(@html_engine)
  end

  # Extracts HEEx templates from a Credo source file.
  @doc false
  @spec templates(Credo.SourceFile.t()) :: list(Template.t())
  def templates(%Credo.SourceFile{} = source_file) do
    source = Credo.SourceFile.source(source_file)

    cond do
      String.ends_with?(source_file.filename, ".html.heex") ->
        [%Template{source: source, line: 1, column: 1}]

      heex_source_file?(source_file.filename) ->
        sigil_templates(source)

      true ->
        []
    end
  end

  # Extracts a HEEx template from a sigil AST node.
  @doc false
  @spec template(Macro.t()) :: Template.t() | nil
  def template({:sigil_H, meta, [{:<<>>, text_meta, parts}, _modifiers]}) do
    source = IO.iodata_to_binary(parts)
    indentation = text_meta[:indentation] || 0

    %Template{
      source: source,
      line: sigil_line(meta),
      column: sigil_column(meta, source, indentation)
    }
  end

  def template(_ast), do: nil

  # Tokenizes a HEEx template into normalized tags.
  @doc false
  @spec tags(Template.t() | String.t()) :: list(Tag.t())
  def tags(%Template{} = template) do
    template
    |> tokens()
    |> Enum.filter(&match?(%Tag{}, &1))
  end

  def tags(source) when is_binary(source) do
    tags(%Template{source: source, line: 1, column: 1})
  end

  # Tokenizes a HEEx template into normalized tokens.
  #
  # Returns an empty list if Phoenix LiveView is unavailable or the template
  # cannot be tokenized.
  @doc false
  @spec tokens(Template.t() | String.t()) :: list(token())
  def tokens(%Template{} = template) do
    if available?() do
      do_tokens(template)
    else
      []
    end
  end

  def tokens(source) when is_binary(source) do
    tokens(%Template{source: source, line: 1, column: 1})
  end

  # Returns whether a normalized tag contains the given attribute.
  @doc false
  @spec has_attr?(Tag.t(), String.t() | atom()) :: boolean()
  def has_attr?(%Tag{attrs: attrs}, name) do
    Enum.any?(attrs, &(&1.name == name))
  end

  defp heex_source_file?(filename) do
    Enum.any?(@heex_extensions, &String.ends_with?(filename, &1))
  end

  defp sigil_templates(source) do
    case Code.string_to_quoted(source, columns: true, token_metadata: true) do
      {:ok, ast} ->
        ast
        |> Macro.prewalk([], &collect_sigil_template/2)
        |> elem(1)
        |> Enum.reverse()

      _error ->
        []
    end
  end

  defp collect_sigil_template(
         {:sigil_H, _meta, [{:<<>>, _text_meta, _parts}, _modifiers]} = ast,
         templates
       ) do
    {ast, [template(ast) | templates]}
  end

  defp collect_sigil_template(ast, templates), do: {ast, templates}

  defp sigil_line(meta) do
    case meta[:delimiter] do
      "\"\"\"" -> (meta[:line] || 1) + 1
      _delimiter -> meta[:line] || 1
    end
  end

  defp sigil_column(meta, _source, indentation) do
    case meta[:delimiter] do
      "\"\"\"" -> indentation + 1
      delimiter -> (meta[:column] || 1) + 2 + String.length(delimiter || "")
    end
  end

  defp do_tokens(%Template{} = template) do
    template.source
    |> tokenize(template)
    |> Enum.flat_map(&normalize_token/1)
  rescue
    _error -> []
  catch
    _kind, _value -> []
  end

  defp tokenize(source, template) do
    case EEx.tokenize(source) do
      {:ok, eex_nodes} ->
        {tokens, cont} =
          Enum.reduce(eex_nodes, {[], {:text, :enabled}}, fn node, acc ->
            tokenize_eex_node(node, acc, template, source)
          end)

        tokenizer_finalize(tokens, "nofile", cont, source)

      _error ->
        []
    end
  end

  defp tokenize_eex_node({:text, text, meta}, {tokens, cont}, template, source) do
    text = List.to_string(text)
    state = tokenizer_init(template.column - 1, "nofile", source)

    meta = [
      line: template.line + meta.line - 1,
      column:
        if meta.line == 1 do
          template.column + meta.column - 1
        else
          meta.column
        end
    ]

    tokenizer_tokenize(text, meta, tokens, cont, state)
  end

  defp tokenize_eex_node({:comment, text, meta}, {tokens, cont}, _template, _source) do
    {[{:eex_comment, List.to_string(text), meta} | tokens], cont}
  end

  defp tokenize_eex_node(
         {type, opt, expr, %{column: column, line: line}},
         {tokens, cont},
         template,
         _source
       )
       when type in @eex_expr do
    expression = List.to_string(expr)
    expression_offset = 1 + Enum.count(opt) + leading_spaces(expression)

    absolute_column =
      if line == 1 do
        template.column + column - 1 + expression_offset
      else
        column + expression_offset
      end

    meta = %{opt: opt, line: template.line + line - 1, column: absolute_column}

    expr = String.trim(expression)

    {[{:eex, type, expr, meta} | tokens], cont}
  end

  defp tokenize_eex_node(_node, acc, _template, _source), do: acc

  defp leading_spaces(expression) do
    expression
    |> String.graphemes()
    |> Enum.take_while(&(&1 in [" ", "\t"]))
    |> Enum.count()
  end

  defp normalize_token({type, name, attrs, meta})
       when type in [:tag, :local_component, :remote_component, :slot] do
    [
      %Tag{
        type: type,
        name: name,
        attrs: Enum.map(attrs, &normalize_attr/1),
        line: meta.line,
        column: meta.column,
        closing: meta[:closing]
      }
    ]
  end

  defp normalize_token({:close, :tag, name, meta}) do
    [
      %CloseTag{
        name: name,
        line: meta.line,
        column: meta.column
      }
    ]
  end

  defp normalize_token({:text, content, meta}) do
    [%Text{content: content, line_end: meta[:line_end]}]
  end

  defp normalize_token({:eex, _type, source, meta}) do
    [
      %Expression{
        source: source,
        line: meta.line,
        column: meta.column
      }
    ]
  end

  defp normalize_token({:body_expr, source, meta}) do
    [
      %Expression{
        source: source,
        line: meta.line,
        column: meta.column
      }
    ]
  end

  defp normalize_token(_token), do: []

  defp normalize_attr({name, value, meta}) do
    %{
      name: name,
      value: value,
      line: meta[:line],
      column: meta[:column]
    }
  end

  defp tokenizer_module do
    Enum.find(@tokenizers, &Code.ensure_loaded?/1)
  end

  defp tokenizer_init(column, file, source) do
    tokenizer = tokenizer_module()
    tokenizer.init(column, file, source, @html_engine)
  end

  defp tokenizer_tokenize(text, meta, tokens, cont, state) do
    tokenizer = tokenizer_module()
    tokenizer.tokenize(text, meta, tokens, cont, state)
  end

  defp tokenizer_finalize(tokens, file, cont, source) do
    tokenizer = tokenizer_module()

    # Phoenix LiveView 1.2.17 added the function that trims leading whitespace.
    if function_exported?(tokenizer, :finalize, 5) do
      tokenizer.finalize(tokens, file, cont, source, &String.trim_leading/1)
    else
      tokenizer.finalize(tokens, file, cont, source)
    end
  end
end
