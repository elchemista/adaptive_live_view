defmodule AdaptiveLiveView.Gateway do
  @moduledoc false

  require Logger
  alias AdaptiveLiveView.Governor

  @max_batch_size 16
  @max_batch_bytes 64 * 1_024
  @max_version 9_007_199_254_740_991
  @statuses %{
    committed: "committed",
    rejected: "rejected",
    conflict: "conflict",
    retry: "retry"
  }

  def max_batch_size, do: @max_batch_size

  def budget(nil, _socket), do: %{budget: Governor.budget()}

  def budget(adapter, socket) do
    with_admission(0, fn budget ->
      case call_adapter(adapter, :context, [socket]) do
        {:ok, {:ok, context}} ->
          put_state(%{budget: budget}, adapter, context)

        {:ok, _unauthorized} ->
          %{budget: budget, error: "unauthorized"}

        :error ->
          %{budget: budget, error: "unavailable"}
      end
    end)
  end

  def sync(adapter, socket, policies, %{"operations" => operations} = params)
      when is_list(operations) and length(operations) in 1..@max_batch_size and
             not is_nil(adapter) do
    if :erlang.external_size(operations) > @max_batch_bytes do
      invalid_batch()
    else
      started = System.monotonic_time()
      count = length(operations)

      reply =
        with_admission(count, fn budget ->
          case call_adapter(adapter, :context, [socket]) do
            {:ok, {:ok, context}} ->
              results = apply_operations(operations, policies, adapter, context)
              reply = %{results: results, budget: budget}

              # The canonical state reaches the page through the LiveView's own
              # re-render, as a patch; a full copy only when the browser asks.
              if params["state"] == true,
                do: put_state(reply, adapter, context),
                else: reply

            {:ok, _unauthorized} ->
              results = Enum.map(operations, &result(operation_id(&1), :rejected, "unauthorized"))
              %{results: results, budget: budget, error: "unauthorized"}

            :error ->
              %{results: [], budget: budget, error: "unavailable"}
          end
        end)

      reply = Map.put_new(reply, :results, [])

      :telemetry.execute(
        [:adaptive_live_view, :sync, :stop],
        %{duration: System.monotonic_time() - started, operations: count},
        %{mode: reply.budget.mode, outcomes: Enum.frequencies_by(reply.results, & &1.status)}
      )

      reply
    end
  end

  def sync(_adapter, _socket, _policies, _params), do: invalid_batch()

  defp invalid_batch, do: %{results: [], budget: Governor.budget(), error: "invalid_batch"}

  defp with_admission(count, fun) do
    case Governor.checkout(count) do
      {:ok, ref, budget} ->
        try do
          fun.(budget)
        after
          Governor.checkin(ref)
        end

      {:busy, budget} ->
        %{budget: budget}
    end
  end

  defp put_state(reply, adapter, context) do
    case call_adapter(adapter, :state, [context]) do
      {:ok, {:ok, state}} when is_map(state) -> Map.put(reply, :state, state)
      {:ok, state} when is_map(state) and not is_struct(state) -> Map.put(reply, :state, state)
      {:ok, {:error, _reason}} -> reply
      {:ok, other} -> invalid_result(adapter, :state, other, reply)
      :error -> reply
    end
  end

  defp apply_operations(operations, policies, adapter, context) do
    Enum.reduce_while(operations, [], fn raw, results ->
      case operation(raw, policies) do
        {:ok, op} ->
          {status, reason} = apply_operation(adapter, context, op)
          next = [result(op.op_id, status, reason) | results]
          if status == :retry, do: {:halt, next}, else: {:cont, next}

        {:error, reason} ->
          {:cont, [result(operation_id(raw), :rejected, reason) | results]}
      end
    end)
    |> Enum.reverse()
  end

  # An exception may come from a transient failure, so the operation is retried.
  # Adapters must make a replay safe, as their contract requires.
  defp apply_operation(adapter, context, op) do
    case call_adapter(adapter, :apply, [context, op]) do
      {:ok, {status, reason} = outcome}
      when is_map_key(@statuses, status) and
             (is_nil(reason) or is_binary(reason) or is_atom(reason)) ->
        outcome

      {:ok, other} ->
        invalid_result(adapter, :apply, other, {:rejected, "invalid_adapter_result"})

      :error ->
        {:retry, "adapter_error"}
    end
  end

  defp call_adapter(adapter, function, args) do
    {:ok, apply(adapter, function, args)}
  rescue
    error ->
      Logger.error(
        "#{inspect(adapter)}.#{function}/#{length(args)} raised: " <>
          Exception.format(:error, error, __STACKTRACE__)
      )

      :error
  catch
    kind, reason when kind in [:exit, :throw] ->
      Logger.error(
        "#{inspect(adapter)}.#{function}/#{length(args)} failed: " <>
          Exception.format(kind, reason, __STACKTRACE__)
      )

      :error
  end

  defp invalid_result(adapter, function, value, fallback) do
    Logger.error("#{inspect(adapter)}.#{function} returned an invalid value: #{inspect(value)}")
    fallback
  end

  defp operation(
         %{
           "op_id" => id,
           "action" => action,
           "target_id" => target,
           "payload" => payload,
           "base_version" => version,
           "schema_version" => 1
         },
         policies
       )
       when is_binary(action) and is_binary(target) and byte_size(target) in 1..128 and
              is_integer(version) and version in 0..@max_version do
    with true <- valid_id?(id),
         %{mode: :deferred} = policy <- Map.get(policies, action),
         true <- valid_payload?(payload, policy) do
      {:ok,
       %{
         op_id: id,
         action: action,
         target_id: target,
         payload: payload,
         base_version: version,
         schema_version: 1
       }}
    else
      false -> {:error, "invalid_operation"}
      _policy -> {:error, "action_not_deferred"}
    end
  end

  defp operation(_raw, _policies), do: {:error, "invalid_operation"}

  defp valid_payload?(%{"value" => value} = payload, %{projection: :toggle}),
    do: map_size(payload) == 1 and is_boolean(value)

  defp valid_payload?(%{"value" => value} = payload, %{max_length: limit})
       when is_binary(value) and byte_size(value) <= 4_096,
       do:
         map_size(payload) == 1 and String.valid?(value) and
           length(String.codepoints(value)) <= limit

  defp valid_payload?(_payload, _policy), do: false

  defp operation_id(%{"op_id" => id}) when is_binary(id) and byte_size(id) <= 128, do: id
  defp operation_id(_raw), do: nil

  defp valid_id?(id) when is_binary(id) and byte_size(id) in 16..128,
    do: Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, id)

  defp valid_id?(_id), do: false

  defp result(id, status, nil), do: %{op_id: id, status: Map.fetch!(@statuses, status)}

  defp result(id, status, reason),
    do: %{op_id: id, status: Map.fetch!(@statuses, status), reason: to_string(reason)}
end
