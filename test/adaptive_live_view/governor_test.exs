defmodule AdaptiveLiveView.GovernorTest do
  use ExUnit.Case, async: false

  alias AdaptiveLiveView.Governor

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
    assert Governor.report_pressure(:test_queue, 0.92) == normal

    for pid <- listeners do
      assert_receive {:capacity, ^pid, %{mode: "degraded", revision: revision}}, 3_000
      assert revision > normal.revision
    end

    assert_receive {Governor, degraded}
    assert degraded == Governor.set_mode(:auto)
    assert degraded == Governor.report_pressure(:test_queue, 0.94)

    assert %{budget: ^degraded, reported_pressure: %{test_queue: %{value: 0.94}}} =
             Governor.diagnostics()

    refute_receive {Governor, _budget}, 50
  end
end
