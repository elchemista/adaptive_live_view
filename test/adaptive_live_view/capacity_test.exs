defmodule AdaptiveLiveView.CapacityTest do
  use ExUnit.Case, async: true

  alias AdaptiveLiveView.Capacity

  test "uses an interval delta and discards incompatible utilization samples" do
    assert Capacity.utilization({2, 200, 300}, {2, 100, 175}) == 0.8
    assert Capacity.utilization({2, 200, 300}, {1, 100, 175}) == nil
    assert Capacity.utilization({2, 200, 300}, {2, 100, 300}) == nil
    assert Capacity.utilization({2, 250, 300}, {2, 100, 175}) == nil
    assert Capacity.utilization({2, 200, 300}, nil) == nil
  end

  test "requires a sustained high threshold and a separate quiet period for each recovery step" do
    state = Capacity.new(enter_ms: 100, stable_ms: 200, recovery_ms: 300)
    state = Capacity.report(state, :database, 0.90, 2_000)

    {state, nil} = Capacity.advance(state, :normal, 20)
    {state, nil} = Capacity.advance(state, :normal, 119)
    {state, :degraded} = Capacity.advance(state, :normal, 120)

    state = Capacity.report(state, :database, 0.80, 2_000)
    {state, nil} = Capacity.advance(state, :degraded, 140)
    {state, nil} = Capacity.advance(state, :degraded, 400)

    state = Capacity.report(state, :database, 0.65, 2_000)
    {state, nil} = Capacity.advance(state, :degraded, 410)
    {state, nil} = Capacity.advance(state, :degraded, 609)
    {state, :recovery} = Capacity.advance(state, :degraded, 610)

    {state, nil} = Capacity.advance(state, :recovery, 620)
    {state, nil} = Capacity.advance(state, :recovery, 919)
    {_state, :normal} = Capacity.advance(state, :recovery, 920)
  end

  test "a second source can prevent recovery until its report expires" do
    state = Capacity.new(enter_ms: 0, stable_ms: 5)
    state = Capacity.report(state, :database, 0.95, 10)
    state = Capacity.report(state, :broker, 0.50, 50)

    {state, :degraded} = Capacity.advance(state, :normal, 0)
    {state, nil} = Capacity.advance(state, :degraded, 9)

    state = Capacity.expire_reports(state, 10)
    {state, nil} = Capacity.advance(state, :degraded, 10)
    {_state, :recovery} = Capacity.advance(state, :degraded, 15)
  end

  test "an intervening measurement resets the pending transition" do
    state = Capacity.new(enter_ms: 20, recovery_ms: 100)
    state = Capacity.report(state, :database, 0.20, 200)
    {state, nil} = Capacity.advance(state, :recovery, 0)

    state = Capacity.report(state, :database, 0.95, 200)
    {state, nil} = Capacity.advance(state, :recovery, 90)
    {_state, :degraded} = Capacity.advance(state, :recovery, 110)
  end

  test "an unavailable configured scheduler sample cannot indicate healthy capacity" do
    state = Capacity.new(scheduler: true, stable_ms: 0)
    state = Capacity.report(state, :database, 0.30, 200)
    assert {_, nil} = Capacity.advance(state, :degraded, 5)
  end
end
