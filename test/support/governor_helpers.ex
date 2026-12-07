defmodule AdaptiveLiveView.GovernorHelpers do
  @moduledoc false
  alias AdaptiveLiveView.Governor

  @doc "Enters `mode` through a real transition, so admission counters start empty."
  def fresh_mode(mode) do
    Governor.set_mode(if mode == :normal, do: :recovery, else: :normal)
    Governor.set_mode(mode)
  end

  @doc "Waits until the current one-second admission window has at least 300 ms left."
  def await_window_start do
    if Integer.mod(System.monotonic_time(:millisecond), 1_000) > 700 do
      Process.sleep(1_000 - Integer.mod(System.monotonic_time(:millisecond), 1_000) + 5)
    end
  end

  def eventually(fun, attempts \\ 100)
  def eventually(_fun, 0), do: raise(ExUnit.AssertionError, message: "condition never held")

  def eventually(fun, attempts) do
    if fun.() do
      :ok
    else
      Process.sleep(10)
      eventually(fun, attempts - 1)
    end
  end
end
