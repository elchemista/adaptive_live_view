defmodule AdaptiveDemoWeb.PingComponent do
  use AdaptiveDemoWeb, :live_component

  @impl true
  def mount(socket), do: {:ok, assign(socket, :count, 0)}

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id} class="online">
      <button id="server-ping" type="button" phx-click="server_ping" phx-target={@myself}>
        Ping server
      </button>
      <output id="server-pings">{@count}</output>
    </div>
    """
  end

  @impl true
  def handle_event("server_ping", _params, socket) do
    if AdaptiveDemo.Board.authorized?(socket.assigns.actor) do
      {:noreply, update(socket, :count, &(&1 + 1))}
    else
      {:noreply, socket}
    end
  end
end
