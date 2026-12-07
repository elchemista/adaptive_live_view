defmodule AdaptiveDemo.Bench.Metrics do
  @moduledoc false
  use GenServer

  @name __MODULE__
  @counters Module.concat(__MODULE__, Counters)
  @views Module.concat(__MODULE__, Views)
  @handler "adaptive-demo-bench"
  @counter_keys [
    :lv_connected_mount,
    :lv_static_mount,
    :lv_adaptive_event,
    :lv_native_event,
    :lv_component_event,
    :lv_render,
    :lv_component_render,
    :sql,
    :sql_read,
    :sql_write,
    :sql_other,
    :sql_error,
    :adaptive_sync,
    :paused_refresh
  ]
  @events [
    [:phoenix, :live_view, :mount, :stop],
    [:phoenix, :live_view, :handle_event, :stop],
    [:phoenix, :live_view, :render, :stop],
    [:phoenix, :live_component, :handle_event, :stop],
    [:adaptive_demo, :repo, :query],
    [:adaptive_live_view, :sync, :stop],
    [:adaptive_live_view, :refresh, :paused]
  ]

  def start_link(sample_ms), do: GenServer.start_link(__MODULE__, sample_ms, name: @name)
  def request(message), do: GenServer.call(@name, message, 10_000)

  @impl true
  def init(sample_ms) do
    :erlang.system_flag(:scheduler_wall_time, true)
    :ets.new(@counters, [:named_table, :public, :set, write_concurrency: true])
    :ets.insert(@counters, Enum.map(@counter_keys, &{&1, 0, 0, 0, 0, 0}))
    :ets.new(@views, [:named_table, :public, :set, write_concurrency: true])
    :ok = :telemetry.attach_many(@handler, @events, &__MODULE__.record/4, nil)
    {:ok, %{phase: nil, sample_ms: sample_ms, pressure: nil}}
  end

  @impl true
  def handle_call(:snapshot, _from, state), do: {:reply, snapshot(), state}
  def handle_call(:footprint, _from, state), do: {:reply, footprint(), state}

  def handle_call(:phase_start, _from, %{phase: nil} = state) do
    start = snapshot()
    tick = make_ref()
    schedule_sample(tick, state.sample_ms)

    phase = %{start: start, peak: start.gauges, tick: tick, samples: 1}
    {:reply, %{started: true}, %{state | phase: phase}}
  end

  def handle_call(:phase_start, _from, state), do: {:reply, {:error, "phase_active"}, state}

  def handle_call(:phase_finish, _from, %{phase: nil} = state),
    do: {:reply, {:error, "phase_missing"}, state}

  def handle_call(:phase_finish, _from, state) do
    finish = snapshot()
    result = summarize(state.phase, finish)
    {:reply, result, %{state | phase: nil}}
  end

  def handle_call({:pressure, workers, duration_ms}, _from, state) do
    stop_pressure(state.pressure)
    id = make_ref()

    pids =
      for _ <- 1..workers do
        pid = spawn(&burn/0)
        {:ok, _timer} = :timer.kill_after(duration_ms, pid)
        pid
      end

    timer = Process.send_after(self(), {:stop_pressure, id}, duration_ms)
    pressure = %{id: id, pids: pids, timer: timer}
    {:reply, %{workers: workers, duration_ms: duration_ms}, %{state | pressure: pressure}}
  end

  def handle_call(:stop_pressure, _from, state) do
    stop_pressure(state.pressure)
    {:reply, %{stopped: true}, %{state | pressure: nil}}
  end

  @impl true
  def handle_info({:sample, tick}, %{phase: %{tick: tick} = phase} = state) do
    phase = %{phase | peak: peaks(phase.peak, gauges()), samples: phase.samples + 1}
    schedule_sample(tick, state.sample_ms)
    {:noreply, %{state | phase: phase}}
  end

  def handle_info({:stop_pressure, id}, %{pressure: %{id: id} = pressure} = state) do
    stop_pressure(pressure)
    {:noreply, %{state | pressure: nil}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    stop_pressure(state.pressure)
    :telemetry.detach(@handler)
    :ok
  end

  def record([:phoenix, :live_view, :mount, :stop], %{duration: duration}, %{socket: socket}, _) do
    key =
      if Phoenix.LiveView.connected?(socket) do
        :ets.insert(@views, {self()})
        :lv_connected_mount
      else
        :lv_static_mount
      end

    count(key, duration)
  end

  def record([:phoenix, :live_view, :handle_event, :stop], %{duration: duration}, meta, _) do
    key =
      if String.starts_with?(meta.event, "adaptive:"),
        do: :lv_adaptive_event,
        else: :lv_native_event

    count(key, duration)
  end

  def record([:phoenix, :live_view, :render, :stop], %{duration: duration}, meta, _) do
    key = if Map.has_key?(meta, :cid), do: :lv_component_render, else: :lv_render
    count(key, duration)
  end

  def record([:phoenix, :live_component, :handle_event, :stop], %{duration: duration}, _, _),
    do: count(:lv_component_event, duration)

  def record([:adaptive_demo, :repo, :query], measurements, metadata, _) do
    query = String.trim_leading(metadata.query)
    total = Map.get(measurements, :total_time, 0)
    queue = Map.get(measurements, :queue_time, 0)
    db = Map.get(measurements, :query_time, 0)
    count(:sql, total, queue, db)

    case query do
      "SELECT " <> _ -> count(:sql_read, total, queue, db)
      "INSERT " <> _ -> count(:sql_write, total, queue, db)
      "UPDATE " <> _ -> count(:sql_write, total, queue, db)
      "DELETE " <> _ -> count(:sql_write, total, queue, db)
      "REPLACE " <> _ -> count(:sql_write, total, queue, db)
      _ -> count(:sql_other, total, queue, db)
    end

    if match?({:error, _}, metadata.result), do: count(:sql_error, total, queue, db)
  end

  def record([:adaptive_live_view, :sync, :stop], measurements, _meta, _) do
    count(:adaptive_sync, measurements.duration, 0, 0, measurements.operations)
  end

  def record([:adaptive_live_view, :refresh, :paused], _, _, _), do: count(:paused_refresh, 0)

  def record(_event, _measurements, _metadata, _config), do: :ok

  defp count(key, elapsed, queue \\ 0, db \\ 0, operations \\ 0) do
    increments = [{2, 1}, {3, elapsed}, {4, queue}, {5, db}, {6, operations}]
    :ets.update_counter(@counters, key, increments, {key, 0, 0, 0, 0, 0})
    :ok
  end

  defp snapshot do
    {cpu_ms, _} = :erlang.statistics(:runtime)
    {reductions, _} = :erlang.statistics(:reductions)

    %{
      sampled_at_us: System.monotonic_time(:microsecond),
      cpu_ms: cpu_ms,
      reductions: reductions,
      scheduler: scheduler_samples(),
      gauges: gauges(),
      counters:
        Map.new(:ets.tab2list(@counters), fn {key, count, duration, queue, db, operations} ->
          {key, %{count: count, duration: duration, queue: queue, db: db, operations: operations}}
        end)
    }
  end

  defp gauges do
    mem = :erlang.memory()
    lv = live_views()

    %{
      beam_memory_bytes: mem[:total],
      beam_process_bytes: mem[:processes],
      beam_binary_bytes: mem[:binary],
      beam_ets_bytes: mem[:ets],
      rss_bytes: rss_bytes(),
      process_count: :erlang.system_info(:process_count),
      run_queue: :erlang.statistics(:total_run_queue_lengths),
      live_view_count: lv.count,
      live_view_bytes: lv.bytes,
      live_view_mailbox_sum: lv.mailbox_sum,
      live_view_mailbox_max: lv.mailbox_max
    }
  end

  defp live_views do
    :ets.foldl(
      fn {pid}, acc ->
        case Process.info(pid, [:memory, :message_queue_len]) do
          [memory: bytes, message_queue_len: length] ->
            %{
              count: acc.count + 1,
              bytes: acc.bytes + bytes,
              mailbox_sum: acc.mailbox_sum + length,
              mailbox_max: max(acc.mailbox_max, length)
            }

          nil ->
            :ets.delete(@views, pid)
            acc
        end
      end,
      %{count: 0, bytes: 0, mailbox_sum: 0, mailbox_max: 0},
      @views
    )
  end

  defp rss_bytes do
    with {:ok, text} <- File.read("/proc/self/status"),
         [_, kilobytes] <- Regex.run(~r/^VmRSS:\s+(\d+)\s+kB$/m, text) do
      String.to_integer(kilobytes) * 1024
    else
      _ -> nil
    end
  end

  defp footprint do
    processes =
      AdaptiveLiveView.Supervisor
      |> Process.whereis()
      |> supervisor_processes()

    memory =
      Enum.reduce(processes, 0, fn pid, bytes ->
        case Process.info(pid, :memory) do
          {:memory, value} -> bytes + value
          nil -> bytes
        end
      end)

    {:ok, modules} = :application.get_key(:adaptive_live_view, :modules)

    beam_files =
      for module <- modules, file = :code.which(module), is_list(file), into: %{} do
        {module, File.stat!(file).size}
      end

    %{
      beam_files_bytes: beam_files,
      beam_total_bytes: beam_files |> Map.values() |> Enum.sum(),
      adaptive_supervision_processes: length(processes),
      adaptive_supervision_process_bytes: memory,
      schedulers_online: :erlang.system_info(:schedulers_online)
    }
  end

  defp supervisor_processes(supervisor) do
    descendants =
      Enum.flat_map(Supervisor.which_children(supervisor), fn
        {_id, pid, :supervisor, _modules} when is_pid(pid) -> supervisor_processes(pid)
        {_id, pid, :worker, _modules} when is_pid(pid) -> [pid]
        _ -> []
      end)

    [supervisor | descendants]
  end

  defp scheduler_samples do
    online = :erlang.system_info(:schedulers_online)

    for {id, active, total} <- :erlang.statistics(:scheduler_wall_time),
        id <= online,
        into: %{},
        do: {Integer.to_string(id), [active, total]}
  end

  defp scheduler_percent(before, after_sample) do
    {active, total} =
      Enum.reduce(after_sample, {0, 0}, fn {id, [active_after, total_after]}, {active, total} ->
        case Map.get(before, id) do
          [active_before, total_before] ->
            {active + active_after - active_before, total + total_after - total_before}

          nil ->
            {active, total}
        end
      end)

    if total > 0, do: Float.round(100.0 * active / total, 2)
  end

  defp summarize(phase, finish) do
    start = phase.start

    %{
      duration_ms: (finish.sampled_at_us - start.sampled_at_us) / 1000,
      cpu_ms: finish.cpu_ms - start.cpu_ms,
      reductions: finish.reductions - start.reductions,
      scheduler_utilization_percent: scheduler_percent(start.scheduler, finish.scheduler),
      samples: phase.samples + 1,
      start: start.gauges,
      finish: finish.gauges,
      peak: peaks(phase.peak, finish.gauges),
      counters: counter_deltas(start.counters, finish.counters)
    }
  end

  defp counter_deltas(before, after_sample) do
    Map.new(after_sample, fn {key, last} ->
      first = Map.get(before, key, %{count: 0, duration: 0, queue: 0, db: 0, operations: 0})

      {key,
       %{
         count: last.count - first.count,
         duration_us: to_microseconds(last.duration - first.duration),
         queue_us: to_microseconds(last.queue - first.queue),
         db_us: to_microseconds(last.db - first.db),
         operations: last.operations - first.operations
       }}
    end)
  end

  defp to_microseconds(value), do: System.convert_time_unit(value, :native, :microsecond)

  defp peaks(previous, current) do
    Map.merge(previous, current, fn _metric, old, new ->
      cond do
        is_nil(old) -> new
        is_nil(new) -> old
        true -> max(old, new)
      end
    end)
  end

  defp schedule_sample(id, delay), do: Process.send_after(self(), {:sample, id}, delay)

  defp stop_pressure(nil), do: :ok

  defp stop_pressure(pressure) do
    Process.cancel_timer(pressure.timer)
    Enum.each(pressure.pids, &Process.exit(&1, :kill))
  end

  defp burn, do: burn()
end
