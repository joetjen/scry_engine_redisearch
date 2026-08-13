defmodule Scry.Engine.RediSearch.QueryStringTest do
  use ExUnit.Case, async: true

  alias Scry.Core.Query
  alias Scry.Engine.RediSearch.QueryString

  describe "compile/1 -- WHERE translation" do
    test "no wheres compiles to *" do
      query = %Query{source: ["t"], select: [{:field, ["name"]}]}
      assert {:ok, %{query_string: "*"}} = QueryString.compile(query)
    end

    test "a single SEARCH clause compiles to @field:(needle)" do
      query = %Query{
        source: ["t"],
        wheres: [{:variant, {:search, ["description"], "wireless"}}],
        select: [{:field, ["name"]}]
      }

      assert {:ok, %{query_string: "(@description:(wireless))"}} = QueryString.compile(query)
    end

    test "AND joins with a space, each side parenthesized" do
      query = %Query{
        source: ["t"],
        wheres: [{:and, {:variant, {:search, ["a"], "x"}}, {:variant, {:search, ["b"], "y"}}}],
        select: [{:field, ["name"]}]
      }

      assert {:ok, %{query_string: "((@a:(x)) (@b:(y)))"}} = QueryString.compile(query)
    end

    test "OR joins with |" do
      query = %Query{
        source: ["t"],
        wheres: [{:or, {:variant, {:search, ["a"], "x"}}, {:variant, {:search, ["b"], "y"}}}],
        select: [{:field, ["name"]}]
      }

      assert {:ok, %{query_string: "((@a:(x))|(@b:(y)))"}} = QueryString.compile(query)
    end

    test "NOT prefixes with -" do
      query = %Query{
        source: ["t"],
        wheres: [{:not, {:variant, {:search, ["a"], "x"}}}],
        select: [{:field, ["name"]}]
      }

      assert {:ok, %{query_string: "(-(@a:(x)))"}} = QueryString.compile(query)
    end

    test "an ordinary :cmp predicate leaf declines" do
      query = %Query{source: ["t"], wheres: [{:cmp, :eq, ["a"], 1}], select: [{:field, ["name"]}]}

      assert QueryString.compile(query) ==
               {:error, {:unsupported, {:construct, :non_search_predicate}}}
    end

    test "a multi-segment SEARCH field path declines -- HASH indexes have flat field names only" do
      query = %Query{
        source: ["t"],
        wheres: [{:variant, {:search, ["a", "b"], "x"}}],
        select: [{:field, ["name"]}]
      }

      assert QueryString.compile(query) ==
               {:error, {:unsupported, {:construct, :search_lhs_not_a_field}}}
    end
  end

  describe "escape/1" do
    test "leaves plain alphanumeric text unchanged" do
      assert QueryString.escape("wireless mouse 123") == "wireless mouse 123"
    end

    test "backslash-escapes a hyphen" do
      assert QueryString.escape("USB-C") == "USB\\-C"
    end

    test "backslash-escapes every documented special character" do
      input = ",.<>{}[]\"':;!@#$%^&*()-+=~|\\"

      expected =
        "\\,\\.\\<\\>\\{\\}\\[\\]\\\"\\'\\:\\;\\!\\@\\#\\$\\%\\^\\&\\*\\(\\)\\-\\+\\=\\~\\|\\\\"

      assert QueryString.escape(input) == expected
    end
  end

  describe "compile/1 -- ORDER BY / LIMIT / OFFSET" do
    test "no order_bys omits sortby" do
      query = %Query{source: ["t"], select: [{:field, ["name"]}]}
      assert {:ok, %{sortby: nil}} = QueryString.compile(query)
    end

    test "relevance() DESC (the native default) omits sortby" do
      query = %Query{
        source: ["t"],
        order_bys: [{{:call, "relevance", []}, :desc}],
        select: [{:field, ["name"]}]
      }

      assert {:ok, %{sortby: nil}} = QueryString.compile(query)
    end

    test "relevance() ASC declines -- SORTBY can't name the implicit score" do
      query = %Query{
        source: ["t"],
        order_bys: [{{:call, "relevance", []}, :asc}],
        select: [{:field, ["name"]}]
      }

      assert {:error, {:unsupported, {:order_by, _}}} = QueryString.compile(query)
    end

    test "a single plain field compiles to an explicit sortby" do
      query = %Query{source: ["t"], order_bys: [{["price"], :desc}], select: [{:field, ["name"]}]}
      assert {:ok, %{sortby: {"price", :desc}}} = QueryString.compile(query)
    end

    test "multiple sort keys decline -- not safely combinable with pushed-down LIMIT/OFFSET" do
      query = %Query{
        source: ["t"],
        order_bys: [{["price"], :asc}, {["name"], :asc}],
        select: [{:field, ["name"]}]
      }

      assert {:error, {:unsupported, {:order_by, _}}} = QueryString.compile(query)
    end

    test "limit/offset compile directly" do
      query = %Query{source: ["t"], limit: 5, offset: 10, select: [{:field, ["name"]}]}
      assert {:ok, %{from: 10, size: 5}} = QueryString.compile(query)
    end

    test "no limit defaults size to a large window, from defaults to 0" do
      query = %Query{source: ["t"], select: [{:field, ["name"]}]}
      assert {:ok, %{from: 0, size: 10_000}} = QueryString.compile(query)
    end
  end

  describe "compile/1 -- relevance() rewrite in select" do
    test "relevance() is rewritten to an ordinary field reference against the synthetic relevance field" do
      query = %Query{
        source: ["t"],
        select: [{:field, ["name"]}, {:computed, "r", {:call, "relevance", []}}]
      }

      assert {:ok, %{query: rewritten}} = QueryString.compile(query)

      assert rewritten.select == [
               {:field, ["name"]},
               {:computed, "r", {:field, [QueryString.relevance_field()]}}
             ]
    end
  end

  describe "compile/1 -- declined constructs" do
    test "GROUP BY declines" do
      query = %Query{source: ["t"], group_bys: [["a"]], select: [{:field, ["a"]}]}
      assert QueryString.compile(query) == {:error, {:unsupported, {:construct, :group_by}}}
    end

    test "HAVING declines" do
      query = %Query{source: ["t"], havings: [{:cmp, :gt, ["n"], 1}], select: [{:field, ["a"]}]}
      assert QueryString.compile(query) == {:error, {:unsupported, {:construct, :having}}}
    end

    test "DISTINCT declines" do
      query = %Query{source: ["t"], distinct: true, select: [{:field, ["a"]}]}
      assert QueryString.compile(query) == {:error, {:unsupported, {:construct, :distinct}}}
    end
  end

  describe "parse_reply/1" do
    test "parses a WITHSCORES reply into {total, rows}" do
      reply = [2, "doc:1", "1.5", ["name", "Alice"], "doc:2", "0.5", ["name", "Bob"]]

      assert {2, rows} = QueryString.parse_reply(reply)

      assert rows == [
               %{"name" => "Alice", QueryString.relevance_field() => 1.5},
               %{"name" => "Bob", QueryString.relevance_field() => 0.5}
             ]
    end

    test "zero results" do
      assert QueryString.parse_reply([0]) == {0, []}
    end
  end
end
