defmodule AdaptiveDemo.LiveAdapter do
  @moduledoc false
  @behaviour AdaptiveLiveView.Adapter

  alias AdaptiveDemo.Board

  @impl true
  def context(%{assigns: %{demo_actor: actor}}) do
    if Board.authorized?(actor), do: {:ok, actor}, else: {:error, "session_expired"}
  end

  def context(_socket), do: {:error, "session_expired"}

  @impl true
  defdelegate state(actor), to: Board

  @impl true
  defdelegate apply(actor, operation), to: Board, as: :apply_operation
end
