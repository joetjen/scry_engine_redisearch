defmodule Scry.Engine.RediSearch.QueryStringPropertyTest do
  @moduledoc """
  Property coverage for `QueryString.escape/1` -- the invariant this
  package's own real, confirmed needle-misinterpretation bug (an
  unescaped `-` silently matched a different document, documented in
  full in `QueryString`'s own moduledoc) depends on: *every* RediSearch
  query-syntax special character appearing anywhere in an arbitrary
  needle must come back backslash-escaped, and every character that
  isn't special must come back completely unchanged -- exactly the
  kind of "must hold for every input" invariant AGENTS.md calls for a
  property test over, not just the handful of hand-picked examples the
  unit tests cover.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Scry.Engine.RediSearch.QueryString

  @special_chars String.to_charlist(",.<>{}[]\"':;!@#$%^&*()-+=~|\\")

  property "every special character in the input is backslash-escaped in the output" do
    check all(text <- StreamData.string(:printable, max_length: 30)) do
      escaped = QueryString.escape(text)

      original_special_count =
        text |> String.graphemes() |> Enum.count(&(&1 in special_strings()))

      escaped_backslash_pairs =
        escaped
        |> String.graphemes()
        |> Enum.chunk_every(2, 1, [""])
        |> Enum.count(fn
          [b, c] -> b == "\\" and c in special_strings()
          _other -> false
        end)

      assert escaped_backslash_pairs == original_special_count
    end
  end

  property "a needle with no special characters at all round-trips unchanged" do
    check all(text <- StreamData.string(?a..?z, max_length: 20)) do
      assert QueryString.escape(text) == text
    end
  end

  defp special_strings, do: Enum.map(@special_chars, &<<&1::utf8>>)
end
