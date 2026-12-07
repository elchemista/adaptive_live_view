defmodule AdaptiveLiveView.Capacity do
  @moduledoc false

  @scheduler_defaults [high: 0.90, low: 0.65]
  @queue_defaults [high: 1.0, low: 0.3]
  @reported_defaults [high: 0.90, low: 0.65]
  # Older configurations placed the sampling timings inside `run_queue`.
  @legacy_queue_keys [:stable_ms, :interval_ms]

  def new(opts) do
    scheduler = policy!(opts[:scheduler], @scheduler_defaults, 1)
    run_queue = policy!(opts[:run_queue], @queue_defaults, :unbounded, @legacy_queue_keys)
    legacy_queue = if is_list(opts[:run_queue]), do: opts[:run_queue], else: []
    stable_ms = duration!(opts, :stable_ms, Keyword.get(legacy_queue, :stable_ms, 5_000), 0)

    state = %{
      interval_ms: duration!(opts, :interval_ms, Keyword.get(legacy_queue, :interval_ms, 500), 1),
      enter_ms: duration!(opts, :enter_ms, if(run_queue && !scheduler, do: 0, else: 1_000), 0),
      stable_ms: stable_ms,
      recovery_ms: duration!(opts, :recovery_ms, stable_ms, 0),
      scheduler: scheduler,
      run_queue: run_queue,
      external: policy!(Keyword.get(opts, :external, true), @reported_defaults, 1),
      last_scheduler: nil,
      observed: %{},
      reported: %{},
      pending: nil
    }

    state
    |> put_observation(:scheduler_utilization, scheduler, nil)
    |> put_observation(:run_queue_per_scheduler, run_queue, nil)
  end

  def initialize(%{scheduler: nil} = state), do: state

  def initialize(state) do
    :erlang.system_flag(:scheduler_wall_time, true)
    %{state | last_scheduler: scheduler_sample()}
  end

  def monitoring?(state) do
    not is_nil(state.scheduler) or not is_nil(state.run_queue) or map_size(state.reported) > 0
  end

  def sample(state, now) do
    state
    |> sample_scheduler()
    |> sample_run_queue()
    |> expire_reports(now)
  end

  def report(%{external: nil} = state, _source, _ratio, _until), do: state

  def report(state, source, ratio, until) do
    observation = state.external |> Map.put(:value, ratio) |> Map.put(:expires_at, until)
    %{state | reported: Map.put(state.reported, source, observation)}
  end

  def expire_reports(state, now) do
    %{
      state
      | reported: Map.reject(state.reported, fn {_source, report} -> now >= report.expires_at end)
    }
  end

  def reset_pending(state), do: %{state | pending: nil}

  def advance(state, mode, now) do
    observations = Map.values(state.observed) ++ Map.values(state.reported)

    hot? =
      Enum.any?(observations, fn %{value: value, high: high} ->
        is_number(value) and value >= high
      end)

    cool? =
      Enum.all?(observations, fn %{value: value, low: low} ->
        is_number(value) and value <= low
      end)

    case {mode, hot?, cool?} do
      {mode, true, _cool?} when mode != :degraded -> hold(state, :degraded, state.enter_ms, now)
      {:degraded, false, true} -> hold(state, :recovery, state.stable_ms, now)
      {:recovery, false, true} -> hold(state, :normal, state.recovery_ms, now)
      _ -> {reset_pending(state), nil}
    end
  end

  @doc false
  def utilization({online, active, total}, {online, last_active, last_total})
      when active >= last_active and total > last_total and
             active - last_active <= total - last_total do
    (active - last_active) / (total - last_total)
  end

  def utilization(_sample, _previous), do: nil

  defp sample_scheduler(%{scheduler: nil} = state), do: state

  defp sample_scheduler(state) do
    sample = scheduler_sample()
    value = utilization(sample, state.last_scheduler)
    state = put_observation(state, :scheduler_utilization, state.scheduler, value)
    %{state | last_scheduler: sample}
  end

  defp sample_run_queue(%{run_queue: nil} = state), do: state

  defp sample_run_queue(state) do
    value = :erlang.statistics(:total_run_queue_lengths) / System.schedulers_online()
    put_observation(state, :run_queue_per_scheduler, state.run_queue, value)
  end

  defp put_observation(state, _name, nil, _value), do: state

  defp put_observation(state, name, policy, value) do
    %{state | observed: Map.put(state.observed, name, Map.put(policy, :value, value))}
  end

  defp scheduler_sample do
    online = System.schedulers_online()

    case :erlang.statistics(:scheduler_wall_time) do
      :undefined ->
        nil

      samples ->
        {scheduler_count, active, total} =
          Enum.reduce(samples, {0, 0, 0}, fn
            {id, active, total}, {count, active_sum, total_sum} when id <= online ->
              {count + 1, active_sum + active, total_sum + total}

            _sample, totals ->
              totals
          end)

        if scheduler_count == online, do: {online, active, total}
    end
  end

  defp hold(%{pending: {mode, started}} = state, mode, duration, now)
       when now - started >= duration,
       do: {reset_pending(state), mode}

  defp hold(state, mode, 0, _now), do: {reset_pending(state), mode}

  defp hold(%{pending: {mode, _started}} = state, mode, _duration, _now), do: {state, nil}
  defp hold(state, mode, _duration, now), do: {%{state | pending: {mode, now}}, nil}

  defp policy!(option, defaults, max, extra_keys \\ [])
  defp policy!(option, _defaults, _max, _extra_keys) when option in [nil, false], do: nil
  defp policy!(true, defaults, _max, _extra_keys), do: Map.new(defaults)

  defp policy!(opts, defaults, max, extra_keys) when is_list(opts) do
    opts = Keyword.validate!(opts, Keyword.keys(defaults) ++ extra_keys)
    %{high: high, low: low} = policy = defaults |> Keyword.merge(opts) |> Map.new()

    if is_number(low) and is_number(high) and low >= 0 and high > low and
         (max == :unbounded or high <= max) do
      Map.take(policy, [:high, :low])
    else
      raise ArgumentError, "capacity thresholds must satisfy 0 <= low < high (maximum #{max})"
    end
  end

  defp policy!(_option, _defaults, _max, _extra_keys),
    do: raise(ArgumentError, "capacity source must be true, false or a keyword list")

  defp duration!(opts, name, default, minimum) do
    value = Keyword.get(opts, name, default)

    if is_integer(value) and value >= minimum do
      value
    else
      raise ArgumentError, "#{name} must be an integer of at least #{minimum} milliseconds"
    end
  end
end
