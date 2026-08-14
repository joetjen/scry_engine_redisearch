defmodule Scry.Engine.RediSearch.QueryString do
  @moduledoc """
  Translates a `Scry.Core.Query.t()` into a real RediSearch query
  string plus `FT.SEARCH` options -- for `Scry.Engine.RediSearch`'s
  own `execute/3`. A genuinely different shape from `scry_engine_
  elasticsearch`'s own structured Query DSL: RediSearch's own query
  language is a single *string* with its own small grammar (implicit
  `AND` via space-separation, `|` for `OR`, a leading `-` for `NOT`,
  `@field:value` for a field-scoped match), not a composable data
  structure -- every combinator here builds that string directly,
  always wrapping each sub-expression in its own parentheses so
  RediSearch's own precedence can never diverge from what the
  predicate tree already encodes, the string-concatenation equivalent
  of `scry_engine_elasticsearch`'s own explicit `bool` nesting.

  ## What compiles

  Every `wheres` leaf must be `{:variant, {:search, [field], needle}}`
  (lang_spec.md §8.5's own `<field> SEARCH <string>`, a *single*-
  segment bare field path only -- RediSearch's default `HASH`-backed
  index schema has flat field names, no nested/dotted-path concept the
  way `scry_engine_elasticsearch`'s own JSON documents do), combined
  via `{:and, ...}`/`{:or, ...}`/`{:not, ...}`. An ordinary `{:cmp,
  ...}`/`{:in, ...}` leaf declines outright -- the identical "no
  schema-level `NOT NULL` guarantee exists to verify against" reasoning
  `scry_engine_elasticsearch`'s own moduledoc gives, confirmed directly
  for RediSearch too: `FT.CREATE` has no required-field concept, and a
  hash can omit any indexed field with no violation (RediSearch even
  added `INDEXEMPTY`/`INDEXMISSING` specifically to let a query *search
  for* an absent value, confirming omission is ordinary, unenforced
  behavior).

  **A stated scope limit found building this, not silently mishandled
  in principle but real and worth naming plainly**: every `SEARCH`
  clause compiles to `@field:(needle)`, RediSearch's own `TEXT`-field
  query syntax -- a `TAG`-typed field (RediSearch's own exact-match,
  no-tokenization field kind, using a distinct `@field:{needle}` query
  syntax) parses that same `(...)` form as syntactically valid but
  semantically different, and simply, quietly matches nothing, not a
  query error. `SEARCH`'s own lang_spec.md §8.5 semantics are
  full-text matching, which is what a `TEXT` field is for -- a `TAG`
  field's own exact-match filtering is arguably outside `SEARCH`'s own
  intended use anyway (closer to the ordinary `WHERE` equality this
  module already declines for schemaless-null-safety reasons), so this
  module makes no attempt to detect a field's real declared type via
  `FT.INFO` before compiling -- an index built for use with this
  package should declare every field `SEARCH` is meant to target as
  `TEXT`.

  ## Needle escaping is a real, confirmed correctness concern, not defensive paranoia

  Confirmed directly against a real index: an *unescaped* needle
  containing one of RediSearch's own query-syntax special characters
  doesn't just risk a parse error -- `@description:USB-C` (searching a
  hash whose real `description` field contains the literal text
  `"USB-C"`) silently matched a *different*, unrelated document,
  because the bare `-` was parsed as the `NOT` operator rather than
  literal text. `escape/1` backslash-escapes every one of RediSearch's
  own documented special characters before a needle ever reaches the
  query string, closing that gap.

  **A real, stated scope limit found in the same investigation**:
  RediSearch tokenizes on the identical special characters (a hyphen
  included) at *index* time too, not just query-parse time -- so an
  escaped needle is protected from being *misinterpreted as an
  operator*, but is not thereby guaranteed to find a compound-word
  match the way a naive substring search might expect (confirmed
  directly: an escaped `USB\\-C` needle found zero results against a
  real `"USB-C Charger"` value, since indexing had already split it
  into separate `usb`/`c` tokens). This package makes no attempt to
  second-guess RediSearch's own tokenizer -- the identical "don't
  control the real engine's own analysis, just hand it the needle
  safely" posture `scry_engine_elasticsearch`'s own `match` query
  translation already takes.

  ## `ORDER BY`/`LIMIT`/`OFFSET`: pushed down together, only when safely expressible

  `SORTBY`, confirmed directly, cannot name the implicit relevance
  score at all (`SORTBY __score` is a real, clean RediSearch error,
  `Property` `__score` `not loaded nor in schema`) -- only an ordinary,
  schema-declared field. `FT.SEARCH` results default to relevance
  order (descending) when no `SORTBY` is given, the identical default
  `scry_engine_elasticsearch`'s own `_score` has -- so `order_bys ==
  []` or exactly `[{relevance(), :desc}]` both compile by omitting
  `SORTBY` entirely, relying on that real default, and a single bare
  field compiles to an explicit `SORTBY field ASC|DESC`. `LIMIT`/
  `OFFSET` only ever push down alongside one of *these* two safe
  shapes -- confirmed directly that `SORTBY` and `LIMIT` combine
  correctly server-side (sort happens before limiting) -- so pushing
  `LIMIT`/`OFFSET` down whenever ordering is *not* one of these two
  shapes (`relevance() ASC`, multiple sort keys, ...) would silently
  return the wrong *set* of rows the identical way `scry_engine_
  redistimeseries`'s own moduledoc found for `TS.RANGE`. Rather than
  build a second, fetch-everything-then-sort-client-side fallback path
  for that case, this module declines it outright -- the same
  "narrower but always correct, never a silent wrong subset" choice
  every adapter in this family already makes when a construct doesn't
  reduce to something safely pushdownable.

  ## Pagination safety, the identical concern `scry_engine_elasticsearch` already guards against

  `FT.SEARCH`'s own default `LIMIT` (when omitted) is `0 10` -- the
  identical silent-truncation trap Elasticsearch's own default `size:
  10` is. An explicit `LIMIT` is therefore always sent (`query.limit`,
  or a large default when none was given); `Scry.Engine.RediSearch.
  execute/3` compares the real total (`FT.SEARCH`'s own reply always
  reports it as the first element, unconditionally, needing no
  `track_total_hits`-style opt-in the way Elasticsearch does) against
  how many rows actually came back, declining with `{:query_error,
  {:result_window_exceeded, total}}` rather than silently returning a
  truncated page when no explicit `LIMIT` was given but more rows
  genuinely matched.
  """

  alias Scry.Core.Query

  @identifier ~r/^[A-Za-z_][A-Za-z0-9_]*$/
  @relevance_field "_scry_relevance"
  @default_size 10_000
  @aggregate_names ~w(sum avg count min max)

  # RediSearch's own documented query-syntax special characters
  # (https://redis.io/docs/latest/develop/ai/search-and-query/advanced-concepts/escaping/),
  # plus a literal backslash itself.
  @special_chars ~r/([,.<>{}\[\]"':;!@#$%^&*()\-+=~|\\])/

  @typedoc "A compiled `FT.SEARCH` request, plus `query` with `relevance()` already rewritten for `Scry.Core.QueryOps.run_flat/3`."
  @type compiled :: %{
          query_string: String.t(),
          sortby: {String.t(), :asc | :desc} | nil,
          from: non_neg_integer(),
          size: pos_integer(),
          query: Query.t()
        }

  @doc """
  Compiles `query` into a real RediSearch query string plus `FT.SEARCH`
  options, all-or-nothing -- this module's own moduledoc has the
  complete "what compiles" reasoning.
  """
  @spec compile(Query.t()) :: {:ok, compiled()} | {:error, {:unsupported, term()}}
  def compile(%Query{} = query) do
    with :ok <- check(query.havings == [], {:construct, :having}),
         :ok <- check(not aggregate_query?(query), {:construct, :group_by}),
         :ok <- check(not query.distinct, {:construct, :distinct}),
         {:ok, query_string} <- translate_wheres(query.wheres),
         {:ok, sortby} <- translate_order_bys(query.order_bys) do
      rewritten_query = %{
        query
        | wheres: [],
          order_bys: [],
          limit: nil,
          offset: nil,
          select: Enum.map(query.select, &rewrite_relevance_body_item/1)
      }

      {:ok,
       %{
         query_string: query_string,
         sortby: sortby,
         from: query.offset || 0,
         size: query.limit || @default_size,
         query: rewritten_query
       }}
    end
  end

  defp check(true, _detail), do: :ok
  defp check(false, detail), do: {:error, {:unsupported, detail}}

  defp aggregate_query?(query),
    do: query.group_bys != [] or Enum.any?(query.select, &aggregate_body_item?/1)

  defp aggregate_body_item?({:computed, _alias, {:call, name, _args}}),
    do: name in @aggregate_names

  defp aggregate_body_item?(_other), do: false

  # ---- WHERE -> query string ------------------------------------------------

  defp translate_wheres([]), do: {:ok, "*"}

  defp translate_wheres(wheres) do
    with {:ok, clauses} <- translate_all(wheres) do
      {:ok, Enum.join(clauses, " ")}
    end
  end

  defp translate_all(predicates) do
    Enum.reduce_while(predicates, {:ok, []}, fn predicate, {:ok, acc} ->
      case translate_predicate(predicate) do
        {:ok, str} -> {:cont, {:ok, acc ++ [str]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp translate_predicate({:variant, {:search, [field], needle}})
       when is_binary(field) and is_binary(needle) do
    if identifier?(field) do
      {:ok, "(@#{field}:(#{escape(needle)}))"}
    else
      {:error, {:unsupported, {:construct, :search_field}}}
    end
  end

  defp translate_predicate({:variant, {:search, _left, _needle}}) do
    {:error, {:unsupported, {:construct, :search_lhs_not_a_field}}}
  end

  defp translate_predicate({:and, l, r}) do
    with {:ok, sl} <- translate_predicate(l), {:ok, sr} <- translate_predicate(r) do
      {:ok, "(#{sl} #{sr})"}
    end
  end

  defp translate_predicate({:or, l, r}) do
    with {:ok, sl} <- translate_predicate(l), {:ok, sr} <- translate_predicate(r) do
      {:ok, "(#{sl}|#{sr})"}
    end
  end

  defp translate_predicate({:not, p}) do
    with {:ok, sp} <- translate_predicate(p) do
      {:ok, "(-#{sp})"}
    end
  end

  # An ordinary `{:cmp, ...}`/`{:in, ...}` leaf -- see this module's
  # own moduledoc, "What compiles" section.
  defp translate_predicate(_other),
    do: {:error, {:unsupported, {:construct, :non_search_predicate}}}

  @doc "Backslash-escapes every RediSearch query-syntax special character in `text` -- see this module's own moduledoc for the real, confirmed matching bug this closes."
  @spec escape(String.t()) :: String.t()
  def escape(text), do: Regex.replace(@special_chars, text, "\\\\\\1")

  defp identifier?(field), do: is_binary(field) and Regex.match?(@identifier, field)

  # ---- ORDER BY -> SORTBY, only when safe to combine with LIMIT/OFFSET ------

  defp translate_order_bys([]), do: {:ok, nil}
  defp translate_order_bys([{{:call, "relevance", []}, :desc}]), do: {:ok, nil}

  defp translate_order_bys([{{:field, [field]}, direction}]) when direction in [:asc, :desc] do
    sortby_field(field, direction)
  end

  defp translate_order_bys([{[field], direction}])
       when direction in [:asc, :desc] and is_binary(field) do
    sortby_field(field, direction)
  end

  defp translate_order_bys(order_bys), do: {:error, {:unsupported, {:order_by, order_bys}}}

  defp sortby_field(field, direction) do
    if identifier?(field) do
      {:ok, {field, direction}}
    else
      {:error, {:unsupported, {:order_by, [field]}}}
    end
  end

  # ---- relevance() rewrite (select only) ------------------------------------

  defp rewrite_relevance_body_item({:computed, alias_name, expr}),
    do: {:computed, alias_name, rewrite_relevance_expr(expr)}

  defp rewrite_relevance_body_item(other), do: other

  defp rewrite_relevance_expr({:call, "relevance", []}), do: {:field, [@relevance_field]}

  defp rewrite_relevance_expr({:call, name, args}),
    do: {:call, name, Enum.map(args, &rewrite_relevance_expr/1)}

  defp rewrite_relevance_expr({:arith, op, left, right}),
    do: {:arith, op, rewrite_relevance_expr(left), rewrite_relevance_expr(right)}

  defp rewrite_relevance_expr({:when, clauses, else_expr}) do
    rewritten_clauses =
      Enum.map(clauses, fn {predicate, expr} -> {predicate, rewrite_relevance_expr(expr)} end)

    {:when, rewritten_clauses, rewrite_relevance_expr(else_expr)}
  end

  defp rewrite_relevance_expr({:distinct, expr}), do: {:distinct, rewrite_relevance_expr(expr)}
  defp rewrite_relevance_expr({:dot, base, path}), do: {:dot, rewrite_relevance_expr(base), path}
  defp rewrite_relevance_expr(other), do: other

  @doc "The synthetic row field `relevance()` is rewritten to -- also used by `Scry.Engine.RediSearch` to populate it from each hit's own real score."
  @spec relevance_field() :: String.t()
  def relevance_field, do: @relevance_field

  @doc """
  Parses a raw `FT.SEARCH ... WITHSCORES` reply (`[total, id, score,
  fields, id, score, fields, ...]`, confirmed directly) into `{total,
  rows}` -- each row a plain string-keyed map of the hash's own real
  field values (returned exactly as Redis Hash storage holds them,
  always strings -- this package doesn't consult the index's own
  `NUMERIC`/`TAG` schema to convert them, a stated, honest scope
  limit) plus this module's own synthetic relevance field.
  """
  @spec parse_reply([term()]) :: {non_neg_integer(), [map()]}
  def parse_reply([total | rest]) do
    rows = rest |> Enum.chunk_every(3) |> Enum.map(&to_row/1)
    {total, rows}
  end

  defp to_row([_id, score, fields]) do
    fields
    |> Enum.chunk_every(2)
    |> Map.new(fn [k, v] -> {to_string(k), v} end)
    |> Map.put(@relevance_field, parse_score(score))
  end

  defp parse_score(v) when is_number(v), do: v * 1.0

  defp parse_score(v) when is_binary(v) do
    case Float.parse(v) do
      {score, _rest} -> score
      :error -> raise ArgumentError, "RediSearch returned a non-numeric score: #{inspect(v)}"
    end
  end
end
