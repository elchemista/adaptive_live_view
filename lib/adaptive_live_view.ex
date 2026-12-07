defmodule AdaptiveLiveView do
  @moduledoc """
  Declares which LiveView events can be projected and synchronized in the browser.

  Use this module after `Phoenix.LiveView`, pass an `AdaptiveLiveView.Adapter`
  for deferred work and expose the manifest and canonical projection to the
  JavaScript hook. Undeclared and server-only events use the usual LiveView path.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4, connected?: 1, push_event: 3, put_private: 3]
  alias AdaptiveLiveView.{Gateway, Governor}

  defmacro __using__(opts) do
    quote do
      import AdaptiveLiveView, only: [adaptive_event: 2]
      import AdaptiveLiveView.Components, only: [adaptive_region: 1]
      Module.register_attribute(__MODULE__, :adaptive_events, accumulate: true)

      @adaptive_options Keyword.validate!(unquote(opts),
                          adapter: nil,
                          only: :all,
                          pause_refresh: []
                        )
      @before_compile AdaptiveLiveView
      Phoenix.LiveView.on_mount(AdaptiveLiveView)
    end
  end

  @doc "Declares an event as local-only, deferred, or server-only."
  defmacro adaptive_event(name, opts) do
    quote do
      @adaptive_events {unquote(name), unquote(opts)}
    end
  end

  defmacro __before_compile__(env) do
    options = Module.get_attribute(env.module, :adaptive_options)
    events = Module.get_attribute(env.module, :adaptive_events)
    policies = Map.new(events, fn {name, opts} -> {validate_name!(name), policy!(name, opts)} end)

    unless options[:only] == :all or
             (is_list(options[:only]) and Enum.all?(options[:only], &is_atom/1)) do
      raise ArgumentError, "only must be :all or a list of LiveView actions"
    end

    unless is_list(options[:pause_refresh]) and Enum.all?(options[:pause_refresh], &is_atom/1) do
      raise ArgumentError, "pause_refresh must be a list of atom invalidation messages"
    end

    if map_size(policies) != length(events) do
      raise ArgumentError, "adaptive event names must be unique in #{inspect(env.module)}"
    end

    if Enum.any?(policies, fn {_name, policy} -> policy.mode == :deferred end) and
         (not is_atom(options[:adapter]) or is_nil(options[:adapter])) do
      raise ArgumentError, "deferred adaptive events require an adapter in #{inspect(env.module)}"
    end

    quote do
      @doc false
      def __adaptive_live_view__ do
        {unquote(Macro.escape(options)), unquote(Macro.escape(policies))}
      end
    end
  end

  @doc "Returns the JSON-compatible manifest for the shared browser runtime."
  def manifest(view) do
    {_options, policies} = view.__adaptive_live_view__()
    policies
  end

  @doc "Reports the current capacity mode of an adaptive socket on this node."
  def mode(socket) do
    case socket.private do
      %{__MODULE__ => %{budget: %{mode: "degraded"}}} -> :degraded
      %{__MODULE__ => %{budget: %{mode: "recovery"}}} -> :recovery
      _private -> :normal
    end
  end

  @doc false
  def on_mount(:default, _params, _session, socket) do
    {options, policies} = socket.view.__adaptive_live_view__()

    if options[:only] == :all or Map.get(socket.assigns, :live_action) in options[:only] do
      {:cont, install(socket, options, policies)}
    else
      {:cont, socket}
    end
  end

  defp install(socket, options, policies) do
    adapter = options[:adapter]
    refresh_messages = MapSet.new(options[:pause_refresh])

    budget =
      if connected?(socket) and (adapter != nil or MapSet.size(refresh_messages) > 0) do
        Governor.subscribe()
        Governor.budget()
      end

    state = %{budget: budget, pending: MapSet.new(), refresh_scheduled?: false}

    socket
    |> assign(:adaptive_budget, budget)
    |> put_private(__MODULE__, state)
    |> attach_hook(__MODULE__, :handle_event, fn
      "adaptive:budget", _params, socket ->
        {:halt, Gateway.budget(adapter, socket), socket}

      "adaptive:sync", params, socket ->
        {:halt, Gateway.sync(adapter, socket, policies, params), socket}

      event, _params, socket ->
        case Map.get(policies, event) do
          %{mode: mode} when mode in [:local_only, :deferred] ->
            {:halt, %{error: "adaptive_binding_required"}, socket}

          _other ->
            {:cont, socket}
        end
    end)
    |> attach_hook(__MODULE__, :handle_info, fn message, socket ->
      handle_info(message, socket, refresh_messages)
    end)
  end

  defp handle_info({Governor, budget}, socket, _refresh_messages) do
    state = socket.private[__MODULE__]

    if state.budget != nil and budget[:revision] != nil and
         state.budget[:revision] != nil and budget.revision <= state.budget.revision do
      {:halt, socket}
    else
      socket
      |> put_private(__MODULE__, schedule_refresh(%{state | budget: budget}))
      |> push_event("adaptive:capacity", budget)
      |> then(&{:halt, &1})
    end
  end

  defp handle_info({__MODULE__, :flush_refresh}, socket, _refresh_messages) do
    state = %{socket.private[__MODULE__] | refresh_scheduled?: false}

    state =
      if mode(socket) == :degraded do
        state
      else
        Enum.each(state.pending, &send(self(), &1))
        %{state | pending: MapSet.new()}
      end

    {:halt, put_private(socket, __MODULE__, state)}
  end

  defp handle_info(message, socket, refresh_messages) do
    state = socket.private[__MODULE__]

    if MapSet.member?(refresh_messages, message) and
         (mode(socket) == :degraded or state.refresh_scheduled?) do
      :telemetry.execute([:adaptive_live_view, :refresh, :paused], %{count: 1}, %{
        view: socket.view
      })

      {:halt,
       put_private(socket, __MODULE__, %{state | pending: MapSet.put(state.pending, message)})}
    else
      {:cont, socket}
    end
  end

  defp schedule_refresh(%{budget: %{mode: "degraded"}} = state), do: state
  defp schedule_refresh(%{refresh_scheduled?: true} = state), do: state

  defp schedule_refresh(state) do
    if MapSet.size(state.pending) > 0 do
      Process.send_after(self(), {__MODULE__, :flush_refresh}, 50 + :rand.uniform(450))
      %{state | refresh_scheduled?: true}
    else
      state
    end
  end

  defp validate_name!(name) when is_binary(name) and byte_size(name) in 1..128 do
    if String.starts_with?(name, ["adaptive:", "lv:"]) do
      raise ArgumentError, "reserved adaptive event name #{inspect(name)}"
    end

    name
  end

  defp validate_name!(name), do: raise(ArgumentError, "invalid event name #{inspect(name)}")

  defp policy!(name, opts) do
    opts = Keyword.validate!(opts, [:mode, :projection, :field, :input, :max_length, :coalesce])
    mode = Keyword.get(opts, :mode, :server_only)

    case mode do
      :server_only ->
        unless Keyword.drop(opts, [:mode]) == [], do: invalid_policy!(name)
        %{mode: mode}

      mode when mode in [:local_only, :deferred] ->
        projection_policy!(name, mode, opts)

      _mode ->
        invalid_policy!(name)
    end
  end

  defp projection_policy!(name, mode, opts) do
    projection = opts[:projection]
    field = field_name(opts[:field])
    input = field_name(Keyword.get(opts, :input, field))
    max_length = Keyword.get(opts, :max_length, 1_024)
    coalesce = opts[:coalesce]

    if projection not in [:set, :toggle, :append, :required] or
         (projection == :required and mode != :local_only) or
         (mode == :local_only and projection != :required) or
         not valid_field?(field) or not valid_field?(input) or max_length not in 1..1_024 or
         (coalesce != nil and
            (mode != :deferred or projection not in [:set, :toggle] or
               not (is_binary(coalesce) or is_atom(coalesce)))) do
      invalid_policy!(name)
    end

    %{
      mode: mode,
      projection: projection,
      field: field,
      input: input,
      max_length: max_length,
      coalesce: if(coalesce, do: to_string(coalesce))
    }
  end

  defp valid_field?(field) do
    is_binary(field) and byte_size(field) in 1..128 and
      field not in ["version", "__proto__", "constructor", "prototype"]
  end

  defp field_name(field) when is_atom(field) and not is_nil(field), do: Atom.to_string(field)
  defp field_name(field), do: field

  defp invalid_policy!(name),
    do: raise(ArgumentError, "invalid adaptive policy for #{inspect(name)}")
end
