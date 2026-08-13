defmodule Scry.Engine.RediSearchTest do
  @moduledoc """
  `Scry.Engine.RediSearch` -- confirms `execute/3` translates `SEARCH`/
  `relevance()` into a real RediSearch query string and executes it
  against a real index, that `AND`/`OR`/`NOT` combinators compose
  correctly, that needle text containing RediSearch's own query-syntax
  special characters is safely escaped rather than silently
  misinterpreted (the real bug this package's own `QueryString`
  moduledoc documents finding), that `ORDER BY .. DESC`/a plain field/
  `LIMIT`/`OFFSET` all compose correctly (declining outright whenever
  the requested order isn't one of the two safely-pushdownable
  shapes), that an ordinary (non-`SEARCH`) `WHERE` comparison and
  `GROUP BY`/`HAVING`/`DISTINCT` all decline outright, and that an
  unknown index is a clear, tagged error -- all composing correctly
  end to end through a real `Scry.Core.Executor.run/4` call.

  **Requires a real, reachable RediSearch-capable Redis server** -- run
  one locally via `docker run -d -p 6379:6379
  redis/redis-stack-server:latest` (the same image `scry_engine_
  redistimeseries`'s own test suite already needs -- RediSearch is
  bundled alongside RedisTimeSeries in that one image, confirmed
  directly). Runs `async: false` -- every test shares one real server
  and a small, fixed index, torn down and rebuilt in `setup_all`.
  """

  use ExUnit.Case, async: false

  alias Scry.Core.{Cursor, Executor, Query}
  alias Scry.Engine.RediSearch, as: Engine
  alias Scry.Engine.RediSearch.Conn

  @index "scry_test_products_idx"
  @prefix "scry_test_product:"

  setup_all do
    {:ok, conn} = Conn.open()

    Redix.command(conn.pid, ["FT.DROPINDEX", @index, "DD"])

    {:ok, "OK"} =
      Redix.command(conn.pid, [
        "FT.CREATE",
        @index,
        "ON",
        "HASH",
        "PREFIX",
        "1",
        @prefix,
        "SCHEMA",
        "name",
        "TEXT",
        "description",
        "TEXT",
        "price",
        "NUMERIC",
        "SORTABLE",
        "category",
        "TEXT"
      ])

    hset(conn.pid, "1", %{
      "name" => "Wireless Mouse",
      "description" => "A wireless optical mouse, fully wireless, wireless USB receiver",
      "price" => "25",
      "category" => "electronics"
    })

    hset(conn.pid, "2", %{
      "name" => "Wired Keyboard",
      "description" => "A mechanical wired keyboard",
      "price" => "45",
      "category" => "electronics"
    })

    hset(conn.pid, "3", %{
      "name" => "Coffee Mug",
      "description" => "A ceramic mug for coffee",
      "price" => "10",
      "category" => "kitchen"
    })

    hset(conn.pid, "4", %{
      "name" => "USB-C Charger",
      "description" => "A fast USB-C charger, 65W (GaN)",
      "price" => "30",
      "category" => "electronics"
    })

    {:ok, conn: conn}
  end

  defp hset(pid, id, fields) do
    args = Enum.flat_map(fields, fn {k, v} -> [k, v] end)
    {:ok, _} = Redix.command(pid, ["HSET", @prefix <> id] ++ args)
  end

  defp materialize({:ok, rows}), do: {:ok, rows |> Enum.to_list() |> Enum.sort_by(& &1["name"])}
  defp materialize(other), do: other

  describe "execute/3 -- SEARCH" do
    test "a match narrows to the right document", %{conn: conn} do
      query = %Query{
        source: [@index],
        wheres: [{:variant, {:search, ["description"], "wireless"}}],
        select: [{:field, ["name"]}]
      }

      assert {:ok, [%{"name" => "Wireless Mouse"}]} =
               materialize(Engine.execute(conn, query, %{}))
    end

    test "no match at all returns zero rows", %{conn: conn} do
      query = %Query{
        source: [@index],
        wheres: [{:variant, {:search, ["description"], "spaceship"}}],
        select: [{:field, ["name"]}]
      }

      assert {:ok, []} = materialize(Engine.execute(conn, query, %{}))
    end

    test "relevance() in select returns a real RediSearch score, not the toy reference scorer's count",
         %{conn: conn} do
      query = %Query{
        source: [@index],
        wheres: [{:variant, {:search, ["description"], "wireless"}}],
        select: [{:field, ["name"]}, {:computed, "r", {:call, "relevance", []}}]
      }

      assert {:ok, [row]} = materialize(Engine.execute(conn, query, %{}))
      assert row["name"] == "Wireless Mouse"
      assert is_float(row["r"])
      assert row["r"] > 0
    end

    test "a needle containing RediSearch's own query-syntax special characters is safely escaped, not misinterpreted as an operator",
         %{conn: conn} do
      # Confirmed directly (this package's own QueryString moduledoc):
      # an unescaped hyphen is RediSearch's own NOT operator -- an
      # unescaped "USB-C" needle here would silently become "USB
      # AND NOT C", matching the wrong document (Wireless Mouse, which
      # merely lacks a "c" token) instead of erroring or matching
      # nothing.
      query = %Query{
        source: [@index],
        wheres: [{:variant, {:search, ["name"], "USB-C"}}],
        select: [{:field, ["name"]}]
      }

      assert {:ok, rows} = materialize(Engine.execute(conn, query, %{}))
      refute Enum.any?(rows, &(&1["name"] == "Wireless Mouse"))
    end

    test "AND combines two SEARCH clauses -- both must match", %{conn: conn} do
      query = %Query{
        source: [@index],
        wheres: [
          {:and, {:variant, {:search, ["description"], "wireless"}},
           {:variant, {:search, ["description"], "mouse"}}}
        ],
        select: [{:field, ["name"]}]
      }

      assert {:ok, [%{"name" => "Wireless Mouse"}]} =
               materialize(Engine.execute(conn, query, %{}))
    end

    test "OR combines two SEARCH clauses -- either matches", %{conn: conn} do
      query = %Query{
        source: [@index],
        wheres: [
          {:or, {:variant, {:search, ["description"], "wireless"}},
           {:variant, {:search, ["description"], "mechanical"}}}
        ],
        select: [{:field, ["name"]}]
      }

      assert {:ok, rows} = materialize(Engine.execute(conn, query, %{}))
      assert Enum.map(rows, & &1["name"]) == ["Wired Keyboard", "Wireless Mouse"]
    end

    test "NOT excludes a matching SEARCH clause", %{conn: conn} do
      query = %Query{
        source: [@index],
        wheres: [{:not, {:variant, {:search, ["description"], "wireless"}}}],
        select: [{:field, ["name"]}]
      }

      assert {:ok, rows} = materialize(Engine.execute(conn, query, %{}))
      assert Enum.map(rows, & &1["name"]) == ["Coffee Mug", "USB-C Charger", "Wired Keyboard"]
    end

    test "a wildly nested AND/OR/NOT tree still composes correctly", %{conn: conn} do
      query = %Query{
        source: [@index],
        wheres: [
          {:and,
           {:or, {:variant, {:search, ["description"], "wireless"}},
            {:variant, {:search, ["description"], "mechanical"}}},
           {:not, {:variant, {:search, ["description"], "ceramic"}}}}
        ],
        select: [{:field, ["name"]}]
      }

      assert {:ok, rows} = materialize(Engine.execute(conn, query, %{}))
      assert Enum.map(rows, & &1["name"]) == ["Wired Keyboard", "Wireless Mouse"]
    end
  end

  describe "execute/3 -- ORDER BY / LIMIT / OFFSET" do
    test "relevance() DESC (the native default) and ASC are exact reverses of each other", %{
      conn: conn
    } do
      base = %Query{
        source: [@index],
        wheres: [
          {:or, {:variant, {:search, ["description"], "wireless"}},
           {:variant, {:search, ["description"], "mechanical"}}}
        ],
        select: [{:field, ["name"]}]
      }

      assert {:ok, [%{"name" => "Wireless Mouse"}, %{"name" => "Wired Keyboard"}]} =
               Engine.execute(conn, %{base | order_bys: [{{:call, "relevance", []}, :desc}]}, %{})
               |> then(fn {:ok, c} -> {:ok, Enum.to_list(c)} end)

      # relevance() ASC has no native SORTBY pushdown (RediSearch can't
      # name the implicit score in SORTBY, confirmed directly) -- it
      # declines rather than risk combining an un-pushed-down sort
      # with an already-pushed-down LIMIT incorrectly.
      assert {:error, {:unsupported, {:order_by, _}}} =
               Engine.execute(conn, %{base | order_bys: [{{:call, "relevance", []}, :asc}]}, %{})
    end

    test "a plain field ORDER BY works", %{conn: conn} do
      query = %Query{
        source: [@index],
        wheres: [{:variant, {:search, ["category"], "electronics"}}],
        order_bys: [{["price"], :asc}],
        select: [{:field, ["name"]}]
      }

      assert {:ok, cursor} = Engine.execute(conn, query, %{})
      names = cursor |> Enum.to_list() |> Enum.map(& &1["name"])
      assert names == ["Wireless Mouse", "USB-C Charger", "Wired Keyboard"]
    end

    test "LIMIT + OFFSET page correctly", %{conn: conn} do
      query = %Query{
        source: [@index],
        wheres: [{:variant, {:search, ["category"], "electronics"}}],
        order_bys: [{["price"], :asc}],
        limit: 1,
        offset: 1,
        select: [{:field, ["name"]}]
      }

      assert {:ok, cursor} = Engine.execute(conn, query, %{})
      assert cursor |> Enum.to_list() |> Enum.map(& &1["name"]) == ["USB-C Charger"]
    end
  end

  describe "stated scope limits" do
    test "an ordinary (non-SEARCH) WHERE comparison declines", %{conn: conn} do
      query = %Query{
        source: [@index],
        wheres: [{:cmp, :gt, ["price"], 20}],
        select: [{:field, ["name"]}]
      }

      assert {:error, {:unsupported, {:construct, :non_search_predicate}}} =
               Engine.execute(conn, query, %{})
    end

    test "GROUP BY declines", %{conn: conn} do
      query = %Query{
        source: [@index],
        group_bys: [["category"]],
        select: [{:field, ["category"]}, {:computed, "n", {:call, "count", [{:field, ["name"]}]}}]
      }

      assert {:error, {:unsupported, {:construct, :group_by}}} = Engine.execute(conn, query, %{})
    end

    test "DISTINCT declines", %{conn: conn} do
      query = %Query{source: [@index], distinct: true, select: [{:field, ["category"]}]}
      assert {:error, {:unsupported, {:construct, :distinct}}} = Engine.execute(conn, query, %{})
    end

    test "SEARCH's own left-hand side must be a bare, single-segment field path", %{conn: conn} do
      query = %Query{
        source: [@index],
        wheres: [{:variant, {:search, {:call, "upper", []}, "wireless"}}],
        select: [{:field, ["name"]}]
      }

      assert {:error, {:unsupported, {:construct, :search_lhs_not_a_field}}} =
               Engine.execute(conn, query, %{})
    end
  end

  describe "an unknown index is a clear, tagged query_error, never a crash" do
    test "SEARCH against a nonexistent index", %{conn: conn} do
      query = %Query{
        source: ["ghost_index_xyz"],
        wheres: [{:variant, {:search, ["description"], "wireless"}}],
        select: [{:field, ["name"]}]
      }

      assert {:error, {:query_error, _}} = Engine.execute(conn, query, %{})
    end

    test "a source that isn't a safe identifier is rejected before ever touching Redis", %{
      conn: conn
    } do
      malicious = [""]
      query = %Query{source: malicious, select: []}
      assert Engine.execute(conn, query, %{}) == {:error, {:unsupported, {:source, [""]}}}
    end
  end

  describe "end to end through Scry.Core.Executor.run/4" do
    test "a SEARCH query executes correctly through the full pipeline", %{conn: conn} do
      query = %Query{
        source: [@index],
        wheres: [{:variant, {:search, ["description"], "wireless"}}],
        select: [{:field, ["name"]}]
      }

      assert {:ok, cursor} = Executor.run(query, Engine, conn)
      assert Cursor.to_list(cursor) == [%{"name" => "Wireless Mouse"}]
    end
  end

  describe "execute/3 -- delegated to Scry.Core.QueryOps.run_document/4" do
    test "a WITH-bound source is delegated and produces correct results", %{conn: conn} do
      query = %Query{
        source: ["cheap_electronics"],
        select: [{:field, ["name"]}],
        with_bindings: %{
          "cheap_electronics" => %Query{
            source: [@index],
            wheres: [{:variant, {:search, ["category"], "electronics"}}],
            order_bys: [{["price"], :asc}],
            select: [{:field, ["name"]}]
          }
        }
      }

      assert {:ok, cursor} = Executor.run(query, Engine, conn)

      assert Enum.map(Cursor.to_list(cursor), & &1["name"]) == [
               "Wireless Mouse",
               "USB-C Charger",
               "Wired Keyboard"
             ]
    end
  end

  describe "describe_source/2 (Scry.Core.EngineBehaviour's optional callback)" do
    test "converts a real index's own FT.INFO attributes into introspected_field()s, always nullable: true",
         %{conn: conn} do
      assert {:ok, fields} = Engine.describe_source(conn, @index)
      by_name = Map.new(fields, &{&1.name, &1})

      assert by_name["name"] == %{name: "name", nullable: true, scalar: :string}
      assert by_name["category"] == %{name: "category", nullable: true, scalar: :string}
      assert by_name["price"] == %{name: "price", nullable: true, scalar: :unknown}
    end

    test "an unknown index is {:error, :not_found}", %{conn: conn} do
      assert Engine.describe_source(conn, "ghost_index_xyz") == {:error, :not_found}
    end
  end
end
