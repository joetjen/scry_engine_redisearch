# scry_engine_redisearch

A real [`Scry.Core.EngineBehaviour`](https://github.com/joetjen/scry_core)
implementation over [RediSearch](https://redis.io/docs/latest/develop/ai/search-and-query/),
via [`redix`](https://hex.pm/packages/redix). Replaces `scry_search`'s
own reference implementation (`Scry.Search.Executor` -- a toy
token-overlap relevance scorer) with genuine `SEARCH`/`relevance()`
execution against a second real full-text engine, after
[`scry_engine_elasticsearch`](https://github.com/joetjen/scry_engine_elasticsearch)
-- confirming the lessons that landing found (a schemaless store has
no `NOT NULL` equivalent to verify against; `ORDER BY`/`LIMIT`/
`OFFSET` pushdown must be all-or-nothing) genuinely generalize to a
structurally different engine.

Named for the driver, product-qualified rather than driver-qualified:
`redix` also backs [`scry_engine_redistimeseries`](https://github.com/joetjen/scry_engine_redistimeseries)
(a different kind contract, same driver), so neither can claim the
bare `scry_engine_redix`.

Source: <https://github.com/joetjen/scry_engine_redisearch>. Specs
live in the separate [`scry`](https://github.com/joetjen/scry)
repository; the behaviour this implements lives in
[`scry_core`](https://github.com/joetjen/scry_core).

## Usage

```elixir
{:ok, conn} = Scry.Engine.RediSearch.Conn.open()

{:ok, query} = Scry.Core.parse(~s(SELECT products_idx WHERE description SEARCH "wireless" { name }))
{:ok, cursor} = Scry.Core.Executor.run(query, Scry.Engine.RediSearch, conn)
rows = Scry.Core.Cursor.to_list(cursor)
# rows == [%{"name" => "Wireless Mouse"}]
```

Creating the RediSearch index (`FT.CREATE`) and populating hash keys
is entirely the caller's own job -- this package is schema-agnostic
and issues nothing but `FT.SEARCH`/`FT.INFO`. Every field `SEARCH` is
meant to target should be declared `TEXT` in the index schema (see
"Scope" below).

### Local development / running the test suite

```sh
docker run -d -p 6379:6379 redis/redis-stack-server:latest
```

RediSearch is bundled alongside RedisTimeSeries in that same image --
the identical container `scry_engine_redistimeseries`'s own test suite
already needs.

## Scope: `SEARCH`/`relevance()` only, and only what's safely pushdownable

Every one of `GROUP BY`/aggregates/`HAVING`/`DISTINCT`, and an
ordinary (non-`SEARCH`) `WHERE` comparison, depends on the same
schema-level `NOT NULL` guarantee the SQL adapters in this family
verify before trusting one. **RediSearch has no equivalent to verify
against at all** -- confirmed directly: `FT.CREATE` has no
required-field concept, and a hash can omit any indexed field with no
violation (RediSearch even added `INDEXEMPTY`/`INDEXMISSING`
specifically to let a query *search for* an absent value). Every
construct depending on that guarantee declines cleanly.

`ORDER BY`/`LIMIT`/`OFFSET` push down together only when the requested
order is one of two safely-pushdownable shapes: the native default
(`relevance()` `DESC`, or no `ORDER BY` at all) or a single ordinary
field. `SORTBY` cannot name the implicit relevance score at all
(confirmed directly: `SORTBY __score` is a real RediSearch error), so
`relevance() ASC` -- and any other `ORDER BY` shape -- declines
outright rather than risk combining an un-pushed-down sort with an
already-pushed-down `LIMIT` incorrectly.

## Two real findings from building this, not assumed

- **An unescaped needle is a real matching bug, not just a parse
  risk.** Confirmed directly against a real index: `@description:USB-C`
  (searching text containing the literal `"USB-C"`) silently matched a
  *different*, unrelated document, because the bare `-` parsed as
  RediSearch's own `NOT` operator. `QueryString.escape/1` backslash-
  escapes every one of RediSearch's own documented special characters
  before a needle ever reaches the query string.
- **RediSearch tokenizes on the same special characters at index
  time, too** -- so escaping protects a needle from being
  *misinterpreted as an operator*, but doesn't thereby guarantee a
  compound-word substring match (an escaped `USB\-C` needle found zero
  results against a real `"USB-C Charger"` value, since indexing had
  already split it into separate `usb`/`c` tokens). This package makes
  no attempt to second-guess RediSearch's own tokenizer, the identical
  "don't control the real engine's own analysis" posture
  `scry_engine_elasticsearch`'s own `match` query translation already
  takes.

## Installation

```elixir
def deps do
  [
    {:scry_engine_redisearch, "~> 0.1.0"}
  ]
end
```

## Documentation

Documentation is generated with [ExDoc](https://github.com/elixir-lang/ex_doc):

- Released versions are published to [HexDocs](https://hexdocs.pm) once the
  package ships, at <https://hexdocs.pm/scry_engine_redisearch>.
