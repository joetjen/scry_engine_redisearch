defmodule Scry.Engine.RediSearch do
  @moduledoc """
  A real `Scry.Core.EngineBehaviour` implementation over
  [RediSearch](https://redis.io/docs/latest/develop/ai/search-and-query/),
  via [`redix`](https://hex.pm/packages/redix). Replaces `scry_search`'s
  own reference implementation (`Scry.Search.Executor` -- a toy
  token-overlap relevance scorer) with genuine `SEARCH`/`relevance()`
  execution against a second real full-text engine, after
  `scry_engine_elasticsearch` -- confirming the lessons that landing
  found (a schemaless store has no `NOT NULL` equivalent to verify
  against; pushdown of `ORDER BY`/`LIMIT`/`OFFSET` must be all-or-
  nothing to avoid silently returning the wrong *set* of rows)
  genuinely generalize to a structurally different engine, not just
  incidental to Elasticsearch's own Query DSL.

  Like `scry_engine_elasticsearch` (and `scry_logic`/`Scry.Logic.
  Executor`, replaced by `scry_engine_episteme`), `search` has no
  separate engine tier in its own reference form -- `Scry.Search.
  Executor` implements `Scry.Core.EngineBehaviour` directly, so this
  package does too, translating the query into a real RediSearch query
  string (`Scry.Engine.RediSearch.QueryString`) rather than calling
  `Scry.Search.Executor` at all.

  `Scry.Engine.RediSearch.QueryString`'s own moduledoc has the full
  account of what compiles, the real needle-escaping bug it closes
  (an unescaped `-` in a needle silently changed which document
  matched, confirmed directly against a real index, not a parse
  error), and why `ORDER BY`/`LIMIT`/`OFFSET` only ever push down
  together, never partially.

  `redix` is its own lightweight `GenServer` wrapping a single
  reconnecting TCP socket (`Scry.Engine.RediSearch.Conn`'s own
  moduledoc has the full reasoning) -- unlike `scry_engine_
  elasticsearch`, no HTTP client or JSON body is involved at all, only
  RESP command arrays, the identical driver and posture `scry_engine_
  redistimeseries` already established.
  """

  @behaviour Scry.Core.EngineBehaviour

  alias Scry.Core.{CombinedQuery, EngineBehaviour, Query, QueryOps}
  alias Scry.Engine.RediSearch.{Conn, QueryString}

  @impl true
  def execute(conn, %CombinedQuery{} = combined, params),
    do: QueryOps.run_document(conn, combined, params, __MODULE__)

  def execute(%Conn{} = conn, %Query{source: source} = query, params) do
    if Enum.any?(query.select, &match?(%Query{}, &1)) or with_bound_source?(query) do
      QueryOps.run_document(conn, query, params, __MODULE__)
    else
      execute_flat(conn, source, query, params)
    end
  end

  defp with_bound_source?(%Query{source: [name], with_bindings: with_bindings}),
    do: Map.has_key?(with_bindings, name)

  defp with_bound_source?(_query), do: false

  defp execute_flat(conn, source, query, params) do
    with {:ok, index} <- index_name(source),
         {:ok, compiled} <- QueryString.compile(query),
         {:ok, reply} <- ft_search(conn, index, compiled) do
      {total, rows} = QueryString.parse_reply(reply)

      if query.limit == nil and total > length(rows) do
        {:error, {:query_error, {:result_window_exceeded, total}}}
      else
        QueryOps.run_flat(rows, compiled.query, params)
      end
    end
  end

  defp index_name([name]) when is_binary(name) and byte_size(name) > 0, do: {:ok, name}
  defp index_name(source), do: {:error, {:unsupported, {:source, source}}}

  defp ft_search(%Conn{pid: pid}, index, compiled) do
    command =
      ["FT.SEARCH", index, compiled.query_string] ++
        sortby_args(compiled.sortby) ++
        [
          "LIMIT",
          Integer.to_string(compiled.from),
          Integer.to_string(compiled.size),
          "WITHSCORES"
        ]

    case Redix.command(pid, command) do
      {:ok, reply} -> {:ok, reply}
      {:error, reason} -> {:error, {:query_error, reason}}
    end
  end

  defp sortby_args(nil), do: []
  defp sortby_args({field, :asc}), do: ["SORTBY", field, "ASC"]
  defp sortby_args({field, :desc}), do: ["SORTBY", field, "DESC"]

  @doc """
  `Scry.Core.EngineBehaviour`'s optional `describe_source/2` callback
  -- converts `source`'s own real `FT.INFO` `attributes` list into
  `introspected_field()`s, `nullable: true` for every field (no
  presence/required concept exists in RediSearch's own schema to
  report anything else, honestly, the identical posture `scry_engine_
  elasticsearch`'s own `describe_source/2` already takes).
  """
  @impl true
  @spec describe_source(Conn.t(), String.t()) ::
          {:ok, [EngineBehaviour.introspected_field()]}
          | {:error, :not_found}
          | {:error, {:introspection_error, term()}}
  def describe_source(%Conn{pid: pid}, source) do
    case Redix.command(pid, ["FT.INFO", source]) do
      {:ok, info} ->
        {:ok, info |> info_map() |> Map.get("attributes", []) |> Enum.map(&introspected_field/1)}

      {:error, %Redix.Error{message: message}} ->
        if String.contains?(String.downcase(message), "index") do
          {:error, :not_found}
        else
          {:error, {:introspection_error, message}}
        end

      {:error, reason} ->
        {:error, {:introspection_error, reason}}
    end
  end

  defp info_map(info),
    do: info |> Enum.chunk_every(2) |> Map.new(fn [k, v] -> {to_string(k), v} end)

  defp introspected_field(attribute) do
    fields = attribute |> Enum.chunk_every(2) |> Map.new(fn [k, v] -> {to_string(k), v} end)
    name = fields["identifier"] || fields["attribute"]
    %{name: to_string(name), nullable: true, scalar: introspected_scalar(fields["type"])}
  end

  defp introspected_scalar("TEXT"), do: :string
  defp introspected_scalar("TAG"), do: :string
  defp introspected_scalar("NUMERIC"), do: :unknown
  defp introspected_scalar(_other), do: :unknown
end
