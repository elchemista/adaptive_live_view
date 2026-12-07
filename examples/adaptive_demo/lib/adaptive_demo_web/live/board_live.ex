defmodule AdaptiveDemoWeb.BoardLive do
  use AdaptiveDemoWeb, :live_view

  use AdaptiveLiveView,
    adapter: AdaptiveDemo.LiveAdapter,
    state: :canonical,
    only: [:adaptive],
    pause_refresh: [:board_changed],
    # The capacity controls must reach the server even while it is degraded.
    except: ["capacity", "simulate_pressure"],
    # The demo rotates identity without renewing the session, so it names the scope.
    scope: :adaptive_scope,
    labels: %{
      "invalid_text" => "Enter between 1 and 60 characters.",
      "invalid_target_or_payload" => "This room does not accept messages."
    }

  alias AdaptiveDemo.Board
  alias AdaptiveDemoWeb.PingComponent
  alias AdaptiveLiveView.Governor

  adaptive_event("validate",
    mode: :local_only,
    projection: :required,
    field: "profile",
    input: "name",
    max_length: 60
  )

  adaptive_event("save_profile",
    mode: :deferred,
    projection: :set,
    field: "profile",
    input: "name",
    max_length: 60,
    coalesce: :latest_per_profile
  )

  adaptive_event("set_like",
    mode: :deferred,
    projection: :toggle,
    field: "liked",
    coalesce: :latest_per_target
  )

  adaptive_event("send_message",
    mode: :deferred,
    projection: :append,
    field: "messages",
    input: "message",
    max_length: 240
  )

  adaptive_event("server_ping", mode: :server_only)

  @capacity_modes %{"normal" => :normal, "degraded" => :degraded, "recovery" => :recovery}

  @impl true
  def mount(_params, %{"demo_actor" => actor}, socket) do
    if Board.authorized?(actor) do
      if connected?(socket), do: Board.subscribe()

      {:ok,
       assign(socket,
         demo_actor: actor,
         canonical: Board.state(actor),
         capacity_controls: Application.get_env(:adaptive_demo, :capacity_controls, false),
         simulated_pressure: nil,
         baseline_error: nil,
         message_revision: 0
       )}
    else
      {:ok, redirect(socket, to: ~p"/")}
    end
  end

  def adaptive_scope(_params, %{"demo_actor" => actor}), do: "demo-board:" <> actor

  @impl true
  def handle_info(:board_changed, socket) do
    {:noreply, refresh(socket)}
  end

  @impl true
  def handle_event("capacity", %{"mode" => mode}, socket)
      when is_map_key(@capacity_modes, mode) do
    if capacity_controls?(socket), do: Governor.set_mode(@capacity_modes[mode])
    {:noreply, socket}
  end

  def handle_event("simulate_pressure", %{"percent" => percent}, socket)
      when percent in ["95", "0"] do
    if capacity_controls?(socket) do
      {percent, ""} = Integer.parse(percent)
      Governor.set_mode(:auto)
      Governor.report_pressure(:demo, percent / 100, ttl_ms: 120_000)
      {:noreply, assign(socket, :simulated_pressure, percent)}
    else
      {:noreply, socket}
    end
  end

  def handle_event(
        "baseline_validate",
        %{"name" => name},
        %{assigns: %{live_action: :baseline}} = socket
      ) do
    error =
      cond do
        String.trim(name) == "" -> "Enter a name."
        length(String.codepoints(String.trim(name))) > 60 -> "Use at most 60 characters."
        true -> nil
      end

    {:noreply, assign(socket, :baseline_error, error)}
  end

  def handle_event(
        "baseline_save_profile",
        %{"name" => name},
        %{assigns: %{live_action: :baseline}} = socket
      ) do
    baseline_operation(socket, "save_profile", "default", name)
  end

  def handle_event("baseline_set_like", _params, %{assigns: %{live_action: :baseline}} = socket) do
    baseline_operation(socket, "set_like", "default", not socket.assigns.canonical.liked)
  end

  def handle_event(
        "baseline_send_message",
        %{"message" => body},
        %{assigns: %{live_action: :baseline}} = socket
      ) do
    baseline_operation(socket, "send_message", "general", body)
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp baseline_operation(socket, action, target, value) do
    operation = %{
      op_id: Ecto.UUID.generate(),
      action: action,
      target_id: target,
      payload: %{"value" => value},
      base_version: socket.assigns.canonical.version,
      schema_version: 1
    }

    case Board.apply_operation(socket.assigns.demo_actor, operation) do
      {:committed, nil} ->
        socket =
          if action == "send_message",
            do: update(socket, :message_revision, &(&1 + 1)),
            else: socket

        {:noreply, socket |> assign(:baseline_error, nil) |> refresh()}

      {_status, reason} ->
        {:noreply, assign(socket, :baseline_error, reason)}
    end
  end

  defp refresh(socket) do
    assign(socket, canonical: Board.state(socket.assigns.demo_actor))
  end

  defp capacity_controls?(socket) do
    socket.assigns.capacity_controls and Board.authorized?(socket.assigns.demo_actor)
  end
end
