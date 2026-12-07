defmodule AdaptiveLiveView.Adapter do
  @moduledoc """
  Server-side domain entry point for adaptive actions.

  Derive the actor from the socket's authenticated session and recheck authorization
  for each target. Scope operation IDs to that actor and store the outcome with the
  mutation in the same database transaction. A repeated ID with different content
  must not apply a second mutation. An adapter returning `:retry` must allow the
  original envelope to be replayed safely.

  ## Failures

    * `context/1` returning `{:error, reason}` makes the browser stop sending and
      show the `unauthorized` state. It probes again later, on focus and on
      reconnection, and resumes once `context/1` succeeds.
    * `apply/2` returning `{:rejected, "unauthorized"}` has the same effect and keeps
      the operation in the browser journal, so it is sent again after a new login
      with the same scope.
    * An exception raised by a callback is logged. In `apply/2` it counts as
      `{:retry, "adapter_error"}` and stops the batch; in `context/1` and `state/1`
      the reply carries `error: "unavailable"` and the browser backs off.
    * A value outside the documented return types is logged and the operation is
      rejected with `"invalid_adapter_result"`.
  """

  @type operation :: %{
          op_id: String.t(),
          action: String.t(),
          target_id: String.t(),
          payload: %{required(String.t()) => term()},
          base_version: non_neg_integer(),
          schema_version: 1
        }

  @type reason :: String.t() | atom() | nil
  @type status :: :committed | :rejected | :conflict | :retry

  @doc "Authorizes access to the projection and returns the server-side actor context."
  @callback context(Phoenix.LiveView.Socket.t()) :: {:ok, term()} | {:error, reason()}

  @doc """
  Returns a JSON-compatible canonical projection with a monotonic integer `version`.

  A plain map is accepted as `{:ok, map}`. Return `{:error, reason}` when the
  projection cannot be read: the reply then omits the state.
  """
  @callback state(context :: term()) :: {:ok, map()} | {:error, reason()} | map()

  @doc "Authorizes, validates, deduplicates and applies an operation."
  @callback apply(context :: term(), operation()) :: {status(), reason()}
end
