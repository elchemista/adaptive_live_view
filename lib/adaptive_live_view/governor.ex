defmodule AdaptiveLiveView.Governor do
  @moduledoc """
  Node-local admission control for the adaptive gateway.

  The governor process samples capacity and decides mode transitions. The hot
  path never calls it: `budget/0`, `checkout/1`, `checkin/1` and
  `admit_refresh/0` read and update a public ETS table owned by the
  application, so they keep answering when the governor's mailbox is busy.

  Mode changes are broadcast using PubSub. Each mode limits batch size, work per
  one-second window, concurrent gateway calls and replayed refresh
  notifications per window. Configure `scheduler: true` to sample the online
  BEAM schedulers at 90%/65% utilization thresholds. A run-queue threshold and
  application reports can drive the same circuit.
  """
  use GenServer
  alias AdaptiveLiveView.Capacity

  @table __MODULE__
  @topic "adaptive_live_view:capacity"
  @window_ms 1_000
  @degraded_retry_ms 5_000
  @concurrency_retry_ms 250
  @max_batch 16
  @config_keys [
    :scheduler,
    :run_queue,
    :external,
    :interval_ms,
    :enter_ms,
    :stable_ms,
    :recovery_ms,
    :normal,
    :recovery
  ]
  @limits %{
    normal: [batch: 8, work: 96, concurrent: 16, refresh: 1_000],
    recovery: [batch: 2, work: 12, concurrent: 3, refresh: 100],
    degraded: [batch: 0, work: 0, concurrent: 0, refresh: 0]
  }
  @unavailable %{mode: "degraded", limit: 0, retry_after_ms: @degraded_retry_ms, revision: 0}

  def start_link(_args), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)

  @doc false
  def create_table do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [
        :named_table,
        :public,
        :set,
        read_concurrency: true,
        write_concurrency: true
      ])
    end

    :ok
  end

  @doc """
  Returns the current mode, maximum batch size, retry hint and revision.

  Reads shared state without messaging the governor process.
  """
  def budget do
    {budget, _limits} = current()
    budget
  end

  @doc "Returns mode, uptime in that mode, admission counts and recent pressure observations."
  def diagnostics, do: GenServer.call(__MODULE__, :diagnostics)

  @doc """
  Reports a normalized 0–1 pressure measurement from a server-side monitor.

  Values outside 0–1 are clamped. Send updates before the TTL (which defaults
  to 10 seconds) to keep the measure active. A report at or below the low
  threshold contributes to recovery. The default external thresholds are 0.90
  and 0.65. Returns `{:ok, budget}`, or `{:error, :external_pressure_disabled}`
  when external reports are turned off.
  """
  def report_pressure(source, ratio, opts \\ []) when is_atom(source) and is_number(ratio) do
    ttl_ms = Keyword.get(opts, :ttl_ms, 10_000)

    unless is_integer(ttl_ms) and ttl_ms > 0 do
      raise ArgumentError, "ttl_ms must be a positive integer"
    end

    GenServer.call(__MODULE__, {:report, source, ratio |> max(0) |> min(1), ttl_ms})
  end

  @doc "Sets a manual mode. Pass `:auto` to return to the configured sampler."
  def set_mode(mode) when mode in [:normal, :degraded, :recovery, :auto],
    do: GenServer.call(__MODULE__, {:set_mode, mode})

  @doc false
  def subscribe, do: Phoenix.PubSub.subscribe(AdaptiveLiveView.PubSub, @topic)

  @doc false
  def checkout(count) when is_integer(count) and count >= 0 do
    {budget, limits} = current()
    work = max(1, count)

    cond do
      budget.mode == "degraded" or count > limits[:batch] ->
        {:busy, budget}

      (retry = consume(:work, budget, work, limits[:work])) != :ok ->
        {:busy, %{budget | retry_after_ms: retry}}

      :ets.update_counter(@table, :active, {2, 1}, {:active, 0}) > limits[:concurrent] ->
        :ets.update_counter(@table, :active, {2, -1})
        refund(:work, budget, work)
        {:busy, %{budget | retry_after_ms: @concurrency_retry_ms}}

      true ->
        ref = make_ref()
        owner = self()
        :ets.insert(@table, {{:permit, ref}, owner})

        if :ets.insert_new(@table, {{:watch, owner}}) do
          GenServer.cast(__MODULE__, {:watch, owner})
        end

        {:ok, ref, budget}
    end
  rescue
    ArgumentError -> {:busy, @unavailable}
  end

  @doc false
  def checkin(ref) do
    case :ets.take(@table, {:permit, ref}) do
      [_permit] -> :ets.update_counter(@table, :active, {2, -1}, {:active, 1})
      [] -> :ok
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Admits one replay of a paused refresh notification.

  Returns `:ok` or `{:busy, retry_after_ms}`.
  """
  def admit_refresh do
    {budget, limits} = current()

    if budget.mode == "degraded" do
      {:busy, @degraded_retry_ms}
    else
      case consume(:refresh, budget, 1, limits[:refresh]) do
        :ok -> :ok
        retry -> {:busy, retry}
      end
    end
  rescue
    ArgumentError -> {:busy, @degraded_retry_ms}
  end

  defp current do
    case :ets.lookup(@table, :config) do
      [{:config, budget, limits}] -> {budget, limits}
      [] -> {@unavailable, @limits.degraded}
    end
  rescue
    ArgumentError -> {@unavailable, @limits.degraded}
  end

  defp consume(kind, budget, amount, limit) do
    now = now()
    window = Integer.floor_div(now, @window_ms)
    key = {kind, budget.revision, window}
    used = :ets.update_counter(@table, key, {2, amount}, {key, 0})

    if used == amount, do: prune_windows(kind, key)

    if used > limit do
      :ets.update_counter(@table, key, {2, -amount})
      max(100, (window + 1) * @window_ms - now)
    else
      :ok
    end
  end

  defp refund(kind, budget, amount) do
    key = {kind, budget.revision, Integer.floor_div(now(), @window_ms)}
    :ets.update_counter(@table, key, {2, -amount}, {key, amount})
  end

  defp prune_windows(kind, {kind, revision, window}) do
    :ets.select_delete(@table, [
      {{{kind, :"$1", :"$2"}, :_},
       [{:orelse, {:"=/=", :"$1", revision}, {:"=/=", :"$2", window}}], [true]}
    ])
  end

  @impl true
  def init(_args) do
    create_table()
    config = Application.get_env(:adaptive_live_view, __MODULE__, [])
    Keyword.validate!(config, @config_keys)
    capacity = config |> Capacity.new() |> Capacity.initialize()
    time = now()

    state = %{
      mode: :normal,
      revision: revision(),
      mode_since: time,
      manual: false,
      capacity: capacity,
      limits: limits!(config),
      timer: nil,
      watched: %{}
    }

    state = state |> adopt_permits() |> publish()
    {:ok, schedule_sample(state), {:continue, :announce}}
  end

  @impl true
  def handle_continue(:announce, state) do
    broadcast_budget(state)
    {:noreply, state}
  end

  @impl true
  def handle_call(:diagnostics, _from, state) do
    time = now()
    capacity = Capacity.expire_reports(state.capacity, time)
    window = Integer.floor_div(time, @window_ms)

    diagnostics = %{
      budget: budget_for(state),
      manual: state.manual,
      mode_duration_ms: time - state.mode_since,
      inflight: counter(:active),
      limits: state.limits,
      window_ms: @window_ms,
      window_work: counter({:work, state.revision, window}),
      window_refresh: counter({:refresh, state.revision, window}),
      measurements: capacity.observed,
      reported_pressure: Map.new(capacity.reported, &remaining_ttl(&1, time))
    }

    {:reply, diagnostics, state}
  end

  def handle_call({:set_mode, :auto}, _from, %{manual: false} = state),
    do: {:reply, budget_for(state), state}

  def handle_call({:set_mode, :auto}, _from, state) do
    time = now()
    capacity = state.capacity |> Capacity.expire_reports(time) |> Capacity.reset_pending()
    state = %{state | manual: false, capacity: capacity}

    state =
      if Capacity.monitoring?(capacity) do
        evaluate_pressure(state, time)
      else
        transition(state, :normal, time, :automatic)
      end

    state = schedule_sample(state)
    {:reply, budget_for(state), state}
  end

  def handle_call({:set_mode, mode}, _from, state) do
    state = %{state | manual: true, capacity: Capacity.reset_pending(state.capacity)}
    state = transition(state, mode, now(), :manual)
    {:reply, budget_for(state), state}
  end

  def handle_call(
        {:report, _source, _ratio, _ttl_ms},
        _from,
        %{capacity: %{external: nil}} = state
      ) do
    {:reply, {:error, :external_pressure_disabled}, state}
  end

  def handle_call({:report, source, ratio, ttl_ms}, _from, state) do
    time = now()

    capacity =
      state.capacity
      |> Capacity.expire_reports(time)
      |> Capacity.report(source, ratio, time + ttl_ms)

    state =
      %{state | capacity: capacity}
      |> evaluate_pressure(time)
      |> schedule_sample()

    {:reply, {:ok, budget_for(state)}, state}
  end

  @impl true
  def handle_cast({:watch, pid}, state), do: {:noreply, watch(state, pid)}

  @impl true
  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    {_pid, watched} = Map.pop(state.watched, ref)
    release_owner(pid)
    {:noreply, %{state | watched: watched}}
  end

  def handle_info(:sample, state) do
    started = System.monotonic_time()
    time = now()
    capacity = Capacity.sample(state.capacity, time)
    state = evaluate_pressure(%{state | capacity: capacity, timer: nil}, time)

    measurements =
      for {name, %{value: value}} <- capacity.observed, is_number(value), into: %{} do
        {name, value}
      end

    :telemetry.execute(
      [:adaptive_live_view, :governor, :sample],
      Map.put(measurements, :duration, System.monotonic_time() - started),
      %{mode: state.mode}
    )

    {:noreply, schedule_sample(state)}
  end

  defp watch(state, pid) do
    if Enum.any?(state.watched, fn {_ref, watched} -> watched == pid end) do
      state
    else
      %{state | watched: Map.put(state.watched, Process.monitor(pid), pid)}
    end
  end

  defp release_owner(pid) do
    released = :ets.select_delete(@table, [{{{:permit, :_}, pid}, [], [true]}])
    if released > 0, do: :ets.update_counter(@table, :active, {2, -released}, {:active, released})
    :ets.delete(@table, {:watch, pid})
  end

  # Permits survive a governor restart because the table belongs to the
  # application. Monitors do not, so they are re-established here.
  defp adopt_permits(state) do
    :ets.match_delete(@table, {{:watch, :_}})
    owners = :ets.select(@table, [{{{:permit, :_}, :"$1"}, [], [:"$1"]}]) |> Enum.uniq()
    :ets.insert(@table, {:active, :ets.select_count(@table, [{{{:permit, :_}, :_}, [], [true]}])})

    Enum.reduce(owners, state, fn pid, state ->
      :ets.insert(@table, {{:watch, pid}})
      watch(state, pid)
    end)
  end

  defp evaluate_pressure(%{manual: true} = state, _time), do: state

  defp evaluate_pressure(state, time) do
    {capacity, next_mode} = Capacity.advance(state.capacity, state.mode, time)
    state = %{state | capacity: capacity}

    if next_mode, do: transition(state, next_mode, time, :pressure), else: state
  end

  defp schedule_sample(%{timer: nil} = state) do
    if Capacity.monitoring?(state.capacity) or (not state.manual and state.mode != :normal) do
      %{state | timer: Process.send_after(self(), :sample, state.capacity.interval_ms)}
    else
      state
    end
  end

  defp schedule_sample(state), do: state

  defp transition(%{mode: mode} = state, mode, _time, _reason), do: state

  defp transition(state, mode, time, reason) do
    next = publish(%{state | mode: mode, revision: revision(), mode_since: time})

    :telemetry.execute(
      [:adaptive_live_view, :governor, :transition],
      %{previous_duration_ms: time - state.mode_since},
      %{from: state.mode, to: mode, reason: reason}
    )

    broadcast_budget(next)
    next
  end

  defp publish(state) do
    :ets.insert(@table, {:config, budget_for(state), Map.fetch!(state.limits, state.mode)})
    :ets.select_delete(@table, [{{{:work, :_, :_}, :_}, [], [true]}])
    :ets.select_delete(@table, [{{{:refresh, :_, :_}, :_}, [], [true]}])
    state
  end

  defp broadcast_budget(state) do
    Phoenix.PubSub.local_broadcast(
      AdaptiveLiveView.PubSub,
      @topic,
      {__MODULE__, budget_for(state)}
    )
  end

  defp budget_for(state) do
    %{
      mode: Atom.to_string(state.mode),
      limit: Map.fetch!(state.limits, state.mode)[:batch],
      retry_after_ms: if(state.mode == :degraded, do: @degraded_retry_ms, else: 0),
      revision: state.revision
    }
  end

  defp counter(key) do
    case :ets.lookup(@table, key) do
      [{^key, value}] -> value
      [] -> 0
    end
  end

  defp remaining_ttl({source, observation}, time) do
    {expires_at, values} = Map.pop!(observation, :expires_at)
    {source, Map.put(values, :ttl_ms, expires_at - time)}
  end

  defp limits!(config) do
    normal = mode_limits!(config, :normal, @limits.normal)

    recovery_defaults =
      Enum.map(@limits.recovery, fn {key, value} ->
        {key, min(value, Keyword.fetch!(normal, key))}
      end)

    recovery = mode_limits!(config, :recovery, recovery_defaults)

    unless Enum.all?(recovery, fn {key, value} -> value <= Keyword.fetch!(normal, key) end) do
      raise ArgumentError, "recovery limits must be at most the corresponding normal limits"
    end

    %{@limits | normal: normal, recovery: recovery}
  end

  defp mode_limits!(config, mode, defaults) do
    limits = config |> Keyword.get(mode, []) |> Keyword.validate!(defaults)
    %{batch: batch, work: work, concurrent: concurrent, refresh: refresh} = Map.new(limits)

    unless is_integer(batch) and batch in 1..@max_batch and is_integer(work) and work >= batch and
             is_integer(concurrent) and concurrent > 0 and is_integer(refresh) and refresh > 0 do
      raise ArgumentError,
            "invalid #{mode} limits: batch must be 1..#{@max_batch}, work at least batch, " <>
              "concurrent and refresh positive"
    end

    limits
  end

  defp revision, do: System.unique_integer([:monotonic, :positive])

  defp now, do: System.monotonic_time(:millisecond)
end
