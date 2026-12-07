defmodule AdaptiveLiveView.Replays do
  @moduledoc false
  # Deduplicates native LiveView events replayed from the browser journal.
  #
  # An entry is `{key, status, pid, inserted_at}` where `key` is
  # `{scope, op_id}`. A replay is claimed as `:running` by the LiveView
  # process that handles it and becomes `:done` after that process rendered
  # the result. A `:running` entry whose process died (a crash in
  # `handle_event`) can be claimed again, so a failed attempt is retried; a
  # `:done` entry, or one still running in a live process, is a duplicate.

  @table __MODULE__
  @ttl_ms :timer.hours(24)

  def create_table do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])
    end

    :ok
  end

  @doc "Returns `:ok` when this process may run the event, `:duplicate` otherwise."
  def claim(key) do
    now = System.monotonic_time(:millisecond)
    maybe_prune(key, now)

    case :ets.lookup(@table, key) do
      [] ->
        if :ets.insert_new(@table, {key, :running, self(), now}), do: :ok, else: :duplicate

      [{^key, :running, pid, _at}] when pid != self() ->
        if Process.alive?(pid), do: :duplicate, else: take_over(key, pid, now)

      [{^key, _status, _pid, _at}] ->
        :duplicate
    end
  rescue
    ArgumentError -> :ok
  end

  @doc "Forgets a claim that was not run, so the browser can send it again."
  def release(key) do
    :ets.select_delete(@table, [{{key, :running, self(), :_}, [], [true]}])
    :ok
  rescue
    ArgumentError -> :ok
  end

  def done(key) do
    :ets.update_element(@table, key, {2, :done})
    :ok
  rescue
    ArgumentError -> :ok
  end

  # Compare-and-swap, so two retries of a crashed attempt do not both run.
  defp take_over(key, dead, now) do
    replaced =
      :ets.select_replace(@table, [
        {{key, :running, dead, :_}, [], [{{{:const, key}, :running, self(), now}}]}
      ])

    if replaced == 1, do: :ok, else: :duplicate
  end

  defp maybe_prune({_scope, op_id}, now) do
    if :erlang.phash2(op_id, 1_000) == 0 do
      :ets.select_delete(@table, [{{:_, :_, :_, :"$1"}, [{:<, :"$1", now - @ttl_ms}], [true]}])
    end
  end
end
