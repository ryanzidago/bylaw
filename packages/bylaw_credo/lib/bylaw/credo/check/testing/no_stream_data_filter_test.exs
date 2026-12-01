defmodule Bylaw.Credo.Check.Testing.NoStreamDataFilterTest do
  use Credo.Test.Case

  alias Bylaw.Credo.Check.Testing.NoStreamDataFilter

  test "reports StreamData.filter and StreamData.bind_filter, with a fix in the message" do
    """
    defmodule ExampleTest do
      use ExUnit.Case, async: true

      test "generates" do
        StreamData.filter(StreamData.integer(), &(&1 > 0))
        StreamData.integer() |> StreamData.filter(&(&1 > 0), 50)
        StreamData.bind_filter(StreamData.integer(), fn x -> {:cont, StreamData.constant(x)} end)
      end
    end
    """
    |> to_source_file("test/example_test.exs")
    |> run_check(NoStreamDataFilter)
    |> assert_issues(fn issues ->
      assert Enum.map(issues, &{&1.line_no, &1.trigger}) == [
               {5, "StreamData.filter"},
               {6, "StreamData.filter"},
               {7, "StreamData.bind_filter"}
             ]

      assert Enum.all?(issues, &(&1.message =~ "FilterTooNarrowError"))
      assert Enum.all?(issues, &(&1.message =~ "min_length"))
    end)
  end

  test "reports StreamData.filter called through an alias" do
    """
    defmodule ExampleTest do
      alias StreamData, as: SD

      test "generates", do: SD.filter(SD.integer(), &(&1 > 0))
    end
    """
    |> to_source_file("test/example_test.exs")
    |> run_check(NoStreamDataFilter)
    |> assert_issue(fn issue -> assert issue.trigger == "StreamData.filter" end)
  end

  test "reports imported filter calls in a file that uses ExUnitProperties" do
    """
    defmodule ExampleTest do
      use ExUnit.Case, async: true
      use ExUnitProperties

      property "positive" do
        check all count <- filter(integer(), &(&1 > 0)),
                  other <- integer() |> bind_filter(fn x -> {:cont, constant(x)} end) do
          assert count > 0 and is_integer(other)
        end
      end
    end
    """
    |> to_source_file("test/example_test.exs")
    |> run_check(NoStreamDataFilter)
    |> assert_issues(fn issues ->
      assert Enum.map(issues, &{&1.line_no, &1.trigger}) == [{6, "filter"}, {7, "bind_filter"}]
    end)
  end

  test "reports imported filter calls in a file that imports StreamData" do
    """
    defmodule ExampleTest do
      import StreamData

      def positive, do: integer() |> filter(&(&1 > 0))
    end
    """
    |> to_source_file("test/support/generators.ex")
    |> run_check(NoStreamDataFilter)
    |> assert_issue(fn issue -> assert issue.trigger == "filter" end)
  end

  test "reports filter clauses in check all and gen all" do
    """
    defmodule ExampleTest do
      use ExUnitProperties

      property "names" do
        check all name <- string(:alphanumeric),
                  name != "",
                  max_runs: 50 do
          assert name != ""
        end
      end

      def pair do
        gen all a <- integer(), b <- integer(), a < b, do: {a, b}
      end
    end
    """
    |> to_source_file("test/example_test.exs")
    |> run_check(NoStreamDataFilter)
    |> assert_issues(fn issues ->
      assert Enum.map(issues, &{&1.line_no, &1.trigger}) == [
               {6, "check all filter clause"},
               {13, "gen all filter clause"}
             ]
    end)
  end

  test "allows generator, binding and option clauses and generators built from valid values" do
    """
    defmodule ExampleTest do
      use ExUnitProperties

      property "names" do
        check all name <- string(:alphanumeric, min_length: 1),
                  {a, b} <- tuple({integer(), positive_integer()}),
                  upper = a + b,
                  size <- one_of([constant(1), member_of([2, 3])]),
                  max_runs: 50 do
          assert upper - b == a and size in 1..3 and name != ""
        end
      end

      def pair do
        gen all a <- integer(), gap <- positive_integer(), b = a + gap do
          {a, b}
        end
      end
    end
    """
    |> to_source_file("test/example_test.exs")
    |> run_check(NoStreamDataFilter)
    |> refute_issues()
  end

  test "allows Enum.filter and a local filter in files without StreamData imports" do
    """
    defmodule ExampleTest do
      use ExUnit.Case, async: true

      test "filters" do
        assert Enum.filter([1, 2], &(&1 > 1)) == [2]
        assert filter([1, 2]) == [2]
      end

      defp filter(list), do: Enum.filter(list, &(&1 > 1))
    end
    """
    |> to_source_file("test/example_test.exs")
    |> run_check(NoStreamDataFilter)
    |> refute_issues()
  end

  test "ignores files outside :included_paths and in :excluded_paths" do
    source = """
    defmodule Example do
      def positive, do: StreamData.filter(StreamData.integer(), &(&1 > 0))
    end
    """

    source
    |> to_source_file("lib/example.ex")
    |> run_check(NoStreamDataFilter)
    |> refute_issues()

    source
    |> to_source_file("test/support/example.ex")
    |> run_check(NoStreamDataFilter, excluded_paths: ["test/support/example.ex"])
    |> refute_issues()
  end
end
