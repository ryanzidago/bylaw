defmodule Bylaw.Credo.Check.Ecto.RequireSessionSettingBeforeDataChangesTest do
  use Credo.Test.Case

  alias Bylaw.Credo.Check.Ecto.RequireSessionSettingBeforeDataChanges

  @params [
    schemas: ["audited"],
    tables: ["shop.locations"],
    required_statement: ~r/SET\s+LOCAL\s+audit\.override_mode\s*=\s*'ignore'/i
  ]

  test "reports row changes on configured tables without the setting" do
    ~S'''
    defmodule Example.Repo.Migrations.Backfill do
      use Ecto.Migration

      @prefix "audited"

      def up do
        execute "UPDATE audited.accounts SET status = 'active'"

        execute """
        INSERT INTO shop.locations (id) VALUES (1)
        """

        execute "DELETE FROM #{@prefix}.sessions"
        repo().update_all("accounts", [set: [status: "x"]], prefix: "audited")
      end

      def down do
        execute "SELECT 1", "delete from Audited.Accounts"
      end
    end
    '''
    |> to_source_file(migration_filename())
    |> run_check(RequireSessionSettingBeforeDataChanges, @params)
    |> assert_issues(5)
    |> assert_issues_match([
      %{line_no: 7, trigger: "UPDATE audited.accounts", message: ~r/audit\\.override_mode/},
      %{line_no: 9, trigger: "INSERT INTO shop.locations"},
      %{line_no: 13, trigger: "DELETE FROM audited.sessions"},
      %{line_no: 14, trigger: "update_all audited.accounts"},
      %{line_no: 18, trigger: "DELETE FROM Audited.Accounts"}
    ])
  end

  test "accepts row changes after the setting in the same function" do
    ~S'''
    defmodule Example.Repo.Migrations.Backfill do
      use Ecto.Migration

      def up do
        execute "SET LOCAL audit.override_mode = 'ignore'"
        execute "UPDATE audited.accounts SET status = 'active'"
        repo().delete_all("accounts", prefix: "audited")
      end

      def down do
        execute """
        SET LOCAL audit.override_mode = 'ignore';
        UPDATE audited.accounts SET status = 'pending';
        """
      end
    end
    '''
    |> to_source_file(migration_filename())
    |> run_check(RequireSessionSettingBeforeDataChanges, @params)
    |> refute_issues()
  end

  test "requires the setting in each function and before the change" do
    ~S'''
    defmodule Example.Repo.Migrations.Backfill do
      use Ecto.Migration

      def up do
        execute "UPDATE audited.accounts SET status = 'active'"
        execute "SET LOCAL audit.override_mode = 'ignore'"
      end

      def down do
        execute "UPDATE audited.accounts SET status = 'pending'"
      end
    end
    '''
    |> to_source_file(migration_filename())
    |> run_check(RequireSessionSettingBeforeDataChanges, @params)
    |> assert_issues(2)
  end

  test "ignores other tables, DDL, function bodies, grants and policies" do
    ~S'''
    defmodule Example.Repo.Migrations.Schema do
      use Ecto.Migration

      def change do
        execute "UPDATE public.accounts SET status = 'active'"
        execute "UPDATE shop.orders SET status = 'active'"
        execute "ALTER TABLE audited.accounts ADD COLUMN note text"
        execute "GRANT INSERT, UPDATE, DELETE ON audited.accounts TO app"
        execute "CREATE POLICY p ON audited.accounts FOR UPDATE USING (true)"

        execute """
        CREATE FUNCTION audited.touch() RETURNS trigger AS $body$
        BEGIN
          UPDATE audited.accounts SET touched = now();
          RETURN NEW;
        END
        $body$ LANGUAGE plpgsql
        """

        repo().update_all("accounts", set: [status: "x"])
      end
    end
    '''
    |> to_source_file(migration_filename())
    |> run_check(RequireSessionSettingBeforeDataChanges, @params)
    |> refute_issues()
  end

  test "skips non-migrations, early migrations and unconfigured use" do
    source = """
    defmodule Example.Repo.Migrations.Backfill do
      use Ecto.Migration

      def up, do: execute("UPDATE audited.accounts SET status = 'active'")

      def down do
        execute "UPDATE audited.accounts SET status = 'active'"
      end
    end
    """

    source
    |> to_source_file("priv/repo/migrations/20200101000000_backfill.exs")
    |> run_check(
      RequireSessionSettingBeforeDataChanges,
      [{:ignore_migrations_before, 20_210_101_000_000} | @params]
    )
    |> refute_issues()

    source
    |> to_source_file(migration_filename())
    |> run_check(RequireSessionSettingBeforeDataChanges, [])
    |> refute_issues()

    "defmodule Example do\n  def up, do: execute(\"UPDATE audited.a SET b = 1\")\nend\n"
    |> to_source_file("lib/example.ex")
    |> run_check(RequireSessionSettingBeforeDataChanges, @params)
    |> refute_issues()
  end

  test "accepts an earlier equivalent call and skips tables before their version" do
    params = [
      tables: [{"shop.orders", 20_260_801_000_000}, "shop.locations"],
      required_statement: ~r/SET LOCAL audit\.override_mode/,
      equivalent_calls: [{Audit.Migrations, :drop_trigger}]
    ]

    source = """
    defmodule Example.Repo.Migrations.Backfill do
      use Ecto.Migration

      def up do
        execute "UPDATE shop.orders SET status = 'paid'"
        Audit.Migrations.drop_trigger("locations", table_prefix: "shop")
        execute "UPDATE shop.locations SET name = 'x'"
      end

      def down do
        Other.drop_trigger("locations")
        execute "UPDATE shop.locations SET name = 'y'"
      end
    end
    """

    source
    |> to_source_file("priv/repo/migrations/20260701000000_backfill.exs")
    |> run_check(RequireSessionSettingBeforeDataChanges, params)
    |> assert_issue(%{line_no: 12, trigger: "UPDATE shop.locations"})

    source
    |> to_source_file("priv/repo/migrations/20260801000000_backfill.exs")
    |> run_check(RequireSessionSettingBeforeDataChanges, params)
    |> assert_issues(2)
  end

  defp migration_filename, do: "priv/repo/migrations/20260801120000_backfill.exs"
end
