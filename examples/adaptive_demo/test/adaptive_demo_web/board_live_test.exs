defmodule AdaptiveDemoWeb.BoardLiveTest do
  use AdaptiveDemoWeb.ConnCase

  import Phoenix.LiveViewTest

  alias AdaptiveLiveView.Governor

  setup do
    Governor.set_mode(:normal)
    on_exit(fn -> Governor.set_mode(:normal) end)
  end

  test "mounts the adaptive board with an ordinary component event", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, "[phx-hook=AdaptiveLiveView]")

    view |> element("#server-ping") |> render_click()
    assert has_element?(view, "#server-pings", "1")
  end

  test "admits a declared deferred event after recovery and rejects a direct push", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    operation_id = Ecto.UUID.generate()

    operation = %{
      op_id: operation_id,
      action: "save_profile",
      target_id: "default",
      payload: %{value: "Adaptive"},
      base_version: 0,
      schema_version: 1
    }

    render_hook(view, "save_profile", %{value: "Bypass"})
    assert_reply view, %{error: "adaptive_binding_required"}

    view |> element("#capacity-degraded") |> render_click()
    render_hook(view, "adaptive:sync", %{operations: [operation]})
    assert_reply view, %{budget: %{mode: "degraded", limit: 0}, results: []}
    assert has_element?(view, "#profile-value", "Guest")

    view |> element("#capacity-recovery") |> render_click()
    render_hook(view, "adaptive:sync", %{operations: [operation]})

    assert_reply view, %{
      budget: %{mode: "recovery"},
      results: [%{op_id: ^operation_id, status: "committed"}]
    }

    # The canonical change reaches the page as a patch, not as the whole state.
    assert has_element?(view, "[phx-hook=AdaptiveLiveView][data-adaptive-patch*=Adaptive]")
    refute has_element?(view, "[phx-hook=AdaptiveLiveView][data-adaptive-state*=Adaptive]")
    assert has_element?(view, "#profile-value", "Adaptive")
    assert has_element?(view, "#canonical-version", "1")
  end

  test "submits the same profile mutation using native LiveView", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/baseline")
    refute has_element?(view, "#adaptive-board")
    refute has_element?(view, "[phx-hook=AdaptiveLiveView]")

    view |> form("#profile-form", %{name: "Baseline"}) |> render_submit()
    assert has_element?(view, "#profile-value", "Baseline")
  end

  test "automatic pressure switches active adaptive views and defers background refreshes", %{
    conn: conn
  } do
    {:ok, first, _html} = live(conn, ~p"/")
    {:ok, second, _html} = live(build_conn(), ~p"/")
    {:ok, baseline, _html} = live(build_conn(), ~p"/baseline")

    on_exit(fn -> Governor.report_pressure(:demo, 0.0, ttl_ms: 100) end)

    first |> element("#pressure-high") |> render_click()
    assert_push_event first, "adaptive:capacity", %{mode: "degraded", limit: 0}, 2_500
    assert_push_event second, "adaptive:capacity", %{mode: "degraded", limit: 0}
    refute_push_event baseline, "adaptive:capacity", %{}

    baseline |> form("#message-form", %{message: "Refresh after pressure"}) |> render_submit()
    assert has_element?(baseline, "#message-list li", "Refresh after pressure")
    refute has_element?(first, "#message-list li", "Refresh after pressure")
    refute has_element?(second, "#message-list li", "Refresh after pressure")

    first |> element("#pressure-low") |> render_click()
    assert_push_event first, "adaptive:capacity", %{mode: "recovery", limit: 2}, 2_500
    assert_push_event second, "adaptive:capacity", %{mode: "recovery", limit: 2}
    assert_push_event second, "adaptive:capacity", %{mode: "normal"}, 2_500

    assert has_element?(first, "#message-list li", "Refresh after pressure")
    assert has_element?(second, "[phx-hook=AdaptiveLiveView][data-adaptive-patch*=Refresh]")
  end
end
