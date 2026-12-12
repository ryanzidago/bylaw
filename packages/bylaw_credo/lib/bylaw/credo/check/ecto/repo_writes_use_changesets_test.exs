defmodule Bylaw.Credo.Check.Ecto.RepoWritesUseChangesetsTest do
  use Credo.Test.Case

  alias Bylaw.Credo.Check.Ecto.RepoWritesUseChangesets

  defp check(source, params \\ [], filename \\ "lib/my_app/locations.ex") do
    source
    |> to_source_file(filename)
    |> run_check(RepoWritesUseChangesets, params)
  end

  test "reports a bare struct literal passed to Repo.insert" do
    """
    defmodule MyApp.Locations do
      alias MyApp.Repo
      def create(name), do: Repo.insert(%MyApp.Location{name: name})
    end
    """
    |> check()
    |> assert_issue(fn issue ->
      assert issue.trigger == "MyApp.Repo.insert"
      assert issue.message =~ "%MyApp.Location{}"
      assert issue.message =~ "changeset"
    end)
  end

  test "reports a bare struct literal piped into Repo.insert!" do
    """
    defmodule MyApp.Locations do
      def create(name), do: %Location{name: name} |> MyApp.Repo.insert!()
    end
    """
    |> check()
    |> assert_issue()
  end

  test "reports Ecto.Changeset.change results passed to Repo.update" do
    """
    defmodule MyApp.Locations do
      import Ecto.Changeset
      def rename(location, name) do
        Repo.update(Ecto.Changeset.change(location, name: name))
        location |> change(name: name) |> Repo.update!()
      end
    end
    """
    |> check()
    |> assert_issues(fn issues -> assert Enum.count(issues) == 2 end)
  end

  test "does not report changesets built by a schema changeset function" do
    """
    defmodule MyApp.Locations do
      def create(attrs) do
        %Location{} |> Location.changeset(attrs) |> Repo.insert()
        Repo.update(Location.changeset(location, attrs))
        Repo.insert_all(Location, [%{name: "a"}])
      end
    end
    """
    |> check()
    |> refute_issues()
  end

  test "does not report allowed schemas, other modules, or files outside included paths" do
    source = """
    defmodule MyApp.Locations do
      def create(name) do
        Repo.insert(%MyApp.Event{name: name})
        Cache.insert(%Location{name: name})
      end
    end
    """

    refute_issues(check(source, allowed_schemas: [MyApp.Event]))
    refute_issues(check(source, [], "test/support/fixtures.ex"))
    refute_issues(check(source, excluded_paths: ["lib/my_app/"]))
  end

  test "does not report a local change function when Ecto.Changeset is not imported" do
    """
    defmodule MyApp.Locations do
      def rename(location), do: location |> change() |> MyApp.Repo.update()
      defp change(location), do: MyApp.Location.changeset(location, %{})
    end
    """
    |> check()
    |> refute_issues()
  end

  test "does not report change writes in allowed change call sites" do
    """
    defmodule MyApp.Settings do
      import Ecto.Changeset

      def update_theme(settings, theme) when is_binary(theme) do
        settings |> change(theme: theme) |> Repo.update()
      end

      defmodule Profile do
        defp save(profile, changes), do: Repo.update(Ecto.Changeset.change(profile, changes))
      end
    end
    """
    |> check(
      allowed_change_call_sites: [
        {MyApp.Settings, :update_theme},
        {MyApp.Settings.Profile, :save}
      ]
    )
    |> refute_issues()
  end

  test "reports change writes and struct literals outside or despite allowed change call sites" do
    """
    defmodule MyApp.Settings do
      import Ecto.Changeset

      def update_theme(settings, theme) do
        Repo.insert(%MyApp.Setting{theme: theme})
        settings |> change(theme: theme) |> Repo.update()
      end

      def update_logo(settings, logo), do: settings |> change(logo: logo) |> Repo.update()
    end

    defmodule MyApp.Other do
      def update_theme(settings, theme), do: Repo.update(Ecto.Changeset.change(settings, theme: theme))
    end
    """
    |> check(allowed_change_call_sites: [{MyApp.Settings, :update_theme}])
    |> assert_issues(fn issues ->
      lines = Enum.map(issues, & &1.line_no)
      assert Enum.sort(lines) == [5, 9, 13]
    end)
  end
end
