defmodule AdaptiveLiveView.GovernorTest do
  use ExUnit.Case, async: false

  import AdaptiveLiveView.GovernorHelpers
  alias AdaptiveLiveView.Governor

  setup do
    on_exit(fn ->
      if Process.whereis(Governor), do: Governor.set_mode(:auto)
    end)
  end

  test "fans pressure transitions out to subscribers once and preserves the active budget" do
    Governor.set_mode(:auto)

    on_exit(fn ->
      Governor.report_pressure(:test_queue, 0, ttl_ms: 1)
      Governor.set_mode(:normal)
      Process.sleep(2)
      Governor.set_mode(:auto)
    end)

    parent = self()

    listeners =
      for _ <- 1..2 do
        spawn_link(fn ->
          Governor.subscribe()
          send(parent, {:subscribed, self()})

          receive do
            {Governor, budget} -> send(parent, {:capacity, self(), budget})
          end
        end)
      end

    for pid <- listeners, do: assert_receive({:subscribed, ^pid})
    :ok = Governor.subscribe()

    normal = Governor.budget()
    assert normal.mode == "normal"
    assert Governor.report_pressure(:test_queue, 0.92) == {:ok, normal}

    for pid <- listeners do
      assert_receive {:capacity, ^pid, %{mode: "degraded", revision: revision}}, 3_000
      assert revision > normal.revision
    end

    assert_receive {Governor, degraded}
    assert degraded == Governor.set_mode(:auto)
    assert {:ok, degraded} == Governor.report_pressure(:test_queue, 0.94)
    assert degraded == Governor.budget()

    assert %{budget: ^degraded, reported_pressure: %{test_queue: %{value: 0.94}}} =
             Governor.diagnostics()

    refute_receive {Governor, _budget}, 50
  end

  test "clamps an out-of-range pressure report instead of crashing the reporter" do
    on_exit(fn -> Governor.report_pressure(:clamped, 0, ttl_ms: 1) end)

    assert {:ok, _budget} = Governor.report_pressure(:clamped, 1.7, ttl_ms: 50)
    assert %{reported_pressure: %{clamped: %{value: 1}}} = Governor.diagnostics()

    assert {:ok, _budget} = Governor.report_pressure(:clamped, -0.5, ttl_ms: 50)
    assert %{reported_pressure: %{clamped: %{value: 0}}} = Governor.diagnostics()
  end

  test "admission keeps answering while the governor process is unresponsive" do
    fresh_mode(:normal)
    governor = Process.whereis(Governor)
    :sys.suspend(governor)

    try do
      assert %{mode: "normal"} = Governor.budget()
      assert {:ok, ref, %{mode: "normal"}} = Governor.checkout(2)
      assert :ok = Governor.checkin(ref)
      assert :ok = Governor.admit_refresh()
    after
      :sys.resume(governor)
    end
  end

  test "limits work per window and reports when the window reopens" do
    fresh_mode(:recovery)
    await_window_start()

    for _ <- 1..6 do
      assert {:ok, ref, _budget} = Governor.checkout(2)
      Governor.checkin(ref)
    end

    assert {:busy, %{mode: "recovery", retry_after_ms: retry}} = Governor.checkout(1)
    assert retry in 100..1_000
    assert {:busy, _budget} = Governor.checkout(3)
  end

  test "limits replayed refresh notifications per window and pauses them in degraded mode" do
    fresh_mode(:recovery)
    await_window_start()

    for _ <- 1..100, do: assert(:ok = Governor.admit_refresh())
    assert {:busy, retry} = Governor.admit_refresh()
    assert retry in 100..1_000

    Governor.set_mode(:degraded)
    assert {:busy, 5_000} = Governor.admit_refresh()
  end

  test "an abandoned permit is released when its owner exits" do
    fresh_mode(:recovery)
    parent = self()

    {worker, monitor} =
      spawn_monitor(fn ->
        for _ <- 1..3, do: {:ok, _, _} = Governor.checkout(1)
        send(parent, :saturated)

        receive do
          :exit -> :ok
        end
      end)

    assert_receive :saturated
    assert {:busy, %{retry_after_ms: retry}} = Governor.checkout(1)
    assert retry > 0
    send(worker, :exit)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}

    eventually(fn ->
      case Governor.checkout(1) do
        {:ok, ref, _budget} -> Governor.checkin(ref) == :ok
        {:busy, _budget} -> false
      end
    end)
  end

  test "permits survive a governor restart and are still released when their owner exits" do
    fresh_mode(:normal)
    parent = self()

    holder =
      spawn(fn ->
        {:ok, _ref, _budget} = Governor.checkout(1)
        send(parent, :holding)

        receive do
          :exit -> :ok
        end
      end)

    assert_receive :holding
    eventually(fn -> Governor.diagnostics().inflight == 1 end)

    old = Process.whereis(Governor)
    Process.exit(old, :kill)
    eventually(fn -> Process.whereis(Governor) not in [nil, old] end)

    assert Governor.diagnostics().inflight == 1
    send(holder, :exit)
    eventually(fn -> Governor.diagnostics().inflight == 0 end)
  end
end
