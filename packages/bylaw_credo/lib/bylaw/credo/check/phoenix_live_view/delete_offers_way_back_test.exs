defmodule Bylaw.Credo.Check.PhoenixLiveView.DeleteOffersWayBackTest do
  use Credo.Test.Case

  alias Bylaw.Credo.Check.PhoenixLiveView.DeleteOffersWayBack

  @params [
    events: [~r/^delete/, ~r/^remove_(?!range$)/],
    undo_flash_key: :undo,
    confirm_component: MyAppWeb.Components.DeleteConfirm
  ]

  defp live_view(handler, template \\ "<p>Hi</p>") do
    """
    defmodule MyAppWeb.ZoneLive do
      use MyAppWeb, :live_view

      #{handler}

      def render(assigns) do
        ~H\"\"\"
        #{template}
        \"\"\"
      end
    end
    """
    |> to_source_file("lib/my_app_web/live/zone_live.ex")
    |> run_check(DeleteOffersWayBack, @params)
  end

  test "passes a delete clause that puts the undo flash" do
    """
    def handle_event("delete", _params, socket) do
      socket =
        socket
        |> put_flash(:info, "Deleted.")
        |> put_flash(:undo, socket.assigns.zone.id)

      {:noreply, socket}
    end
    """
    |> live_view()
    |> refute_issues()
  end

  test "passes a delete clause in a view that renders delete_confirm" do
    """
    def handle_event("delete_account", _params, socket) do
      {:noreply, put_flash(socket, :info, "Deleted.")}
    end
    """
    |> live_view(~s(<.delete_confirm id="confirm" title="Delete?" />))
    |> refute_issues()
  end

  test "reports a delete clause that only puts an info flash" do
    """
    def handle_event("remove_rule", %{"id" => _} = params, socket) do
      {:noreply, put_flash(socket, :info, "Rule removed.")}
    end
    """
    |> live_view()
    |> assert_issue()
  end

  test "ignores events outside the configured patterns" do
    """
    def handle_event("remove_range", _params, socket), do: {:noreply, socket}
    def handle_event("save", _params, socket), do: {:noreply, put_flash(socket, :info, "Saved.")}
    """
    |> live_view()
    |> refute_issues()
  end

  test "the message names the event and both ways to fix it" do
    """
    def handle_event("delete", _params, socket) do
      {:noreply, put_flash(socket, :info, "Deleted.")}
    end
    """
    |> live_view()
    |> assert_issue(fn issue ->
      assert issue.message =~ "MyAppWeb.ZoneLive"
      assert issue.message =~ ~s("delete")
      assert issue.message =~ "put_flash(socket, :undo, token)"
      assert issue.message =~ "MyAppWeb.Components.DeleteConfirm"
    end)
  end
end
