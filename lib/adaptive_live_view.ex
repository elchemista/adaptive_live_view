defmodule AdaptiveLiveView do
  @moduledoc """
  Declares which LiveView events can be projected and synchronized in the browser.

  Use this module after `Phoenix.LiveView`, pass an `AdaptiveLiveView.Adapter`
  for deferred work and expose the manifest and canonical projection to the
  JavaScript hook. Undeclared and server-only events use the usual LiveView path.

  ## Options

    * `:adapter` - the `AdaptiveLiveView.Adapter` that applies deferred events.
    * `:only` - `:all` (default) or the list of `live_action`s where the gateway
      is active. It is checked on every event, so `push_patch` between actions
      is handled.
    * `:state` - the assign holding the canonical projection (for example
      `:canonical`). Required when the view declares adaptive events.
    * `:labels` - a map of label overrides, or the name of a public 0-arity
      function of the view called at render time (so Gettext uses the current
      locale). See `AdaptiveLiveView.Components.default_labels/0`.
    * `:scope` - the name of a `function(params, session)` in the view returning
      the journal scope. By default a hash of the view, route parameters and
      the session CSRF token, which rotates on login and logout.
    * `:root` - `true` (default) wraps the whole template in the adaptive
      region; LiveView keeps patching it and the runtime only owns the
      `data-adaptive-*` elements. Pass `false` to place `<.adaptive_region>`
      yourself.
    * `:pause_refresh` - tags of invalidation messages to hold while the node is
      degraded. `:post_changed` matches `:post_changed` and `{:post_changed, ...}`.
      Held messages are deduplicated and replayed within the governor's
      `refresh` limit once capacity returns.
  """

  import Phoenix.Component, only: [assign: 3]

  @max_replay_batch 16
  @max_replay_bytes 256 * 1_024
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
                          pause_refresh: [],
                          state: nil,
                          scope: nil,
                          labels: %{},
                          root: true,
                          defer: :all,
                          except: [],
                          coalesce: true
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

    unless is_nil(options[:state]) or is_atom(options[:state]) do
      raise ArgumentError, "state must be the name of the assign holding the canonical projection"
    end

    unless is_nil(options[:scope]) or is_atom(options[:scope]) do
      raise ArgumentError, "scope must be the name of a function/2 in #{inspect(env.module)}"
    end

    unless is_map(options[:labels]) or is_atom(options[:labels]) do
      raise ArgumentError, "labels must be a map or the name of a function/0 in the view"
    end

    unless options[:defer] in [:all, false] or
             (is_list(options[:defer]) and Enum.all?(options[:defer], &is_binary/1)) do
      raise ArgumentError, "defer must be :all, false or a list of event names"
    end

    unless is_list(options[:except]) and Enum.all?(options[:except], &is_binary/1) do
      raise ArgumentError, "except must be a list of event names"
    end

    wrap? = options[:root] != false and (map_size(policies) > 0 or options[:defer] != false)

    if wrap? and map_size(policies) > 0 and is_nil(options[:state]) do
      raise ArgumentError,
            "#{inspect(env.module)} declares adaptive events: pass `state: :assign_name` " <>
              "naming the assign that holds the canonical projection, or `root: false` " <>
              "to place <.adaptive_region> yourself"
    end

    if wrap? and not Module.defines?(env.module, {:render, 1}) do
      raise ArgumentError,
            "#{inspect(env.module)} has no render/1: `use AdaptiveLiveView` must come after " <>
              "`use Phoenix.LiveView` and the module needs a render/1 or a colocated template"
    end

    root =
      if wrap? do
        quote do
          defoverridable render: 1

          # The whole template becomes the adaptive region.
          def render(assigns) do
            AdaptiveLiveView.Components.__root__(__MODULE__, assigns, super(assigns))
          end
        end
      end

    quote do
      @doc false
      def __adaptive_live_view__ do
        {unquote(Macro.escape(options)), unquote(Macro.escape(policies))}
      end

      unquote(root)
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
  def on_mount(:default, params, session, socket) do
    {options, _policies} = socket.view.__adaptive_live_view__()

    socket =
      socket
      |> assign(:adaptive_scope, scope(socket.view, options[:scope], params, session))
      |> install(options)

    {:cont, socket}
  end

  # The scope keys the browser journal. By default it changes with the view,
  # the route parameters and the session's CSRF token, which Phoenix renews on
  # login and logout (`configure_session(renew: true)`), so identities never
  # share a journal. Only a hash reaches the browser.
  defp scope(view, nil, params, session) do
    params =
      if is_map(params),
        do: Map.reject(params, fn {key, _} -> String.starts_with?(key, "_") end),
        else: %{}

    identity =
      Map.get(session, "_csrf_token") || :erlang.term_to_binary(session, [:deterministic])

    :crypto.hash(:sha256, [
      inspect(view),
      0,
      :erlang.term_to_binary(params, [:deterministic]),
      0,
      identity
    ])
    |> Base.url_encode64(padding: false)
    |> binary_part(0, 32)
  end

  defp scope(view, function, params, session), do: apply(view, function, [params, session])

  # Hooks are always attached: `live_action` can change with `push_patch`
  # without running `on_mount` again, so `only:` is checked on every event.
  defp install(socket, options) do
    budget =
      if connected?(socket) and
           (options[:adapter] != nil or options[:pause_refresh] != [] or options[:defer] != false) do
        Governor.subscribe()
        Governor.budget()
      end

    state = %{
      budget: budget,
      pending: MapSet.new(),
      replaying: MapSet.new(),
      flush: nil,
      replays: [],
      inbox: [],
      inbox_flush: nil
    }

    socket
    |> assign(:adaptive_budget, budget)
    |> put_private(__MODULE__, state)
    |> attach_hook(__MODULE__, :handle_event, &__handle_event__/3)
    |> attach_hook(__MODULE__, :handle_info, &__handle_info__/2)
    |> attach_hook(__MODULE__, :after_render, &__after_render__/1)
  end

  @doc false
  def __handle_event__(event, %{"_adaptive_op" => op_id} = params, socket)
      when is_binary(op_id) and byte_size(op_id) in 16..128 do
    {options, _policies} = socket.view.__adaptive_live_view__()

    if options[:defer] != false and active?(socket, options) do
      replay(event, op_id, socket)
    else
      handle_declared(event, params, socket, options)
    end
  end

  def __handle_event__("adaptive:replay", %{"events" => events}, socket)
      when is_list(events) and length(events) in 1..@max_replay_batch do
    {options, _policies} = socket.view.__adaptive_live_view__()

    if options[:defer] != false and active?(socket, options) and
         :erlang.external_size(events) <= @max_replay_bytes do
      replay_batch(events, socket)
    else
      {:halt, %{error: "adaptive_disabled"}, socket}
    end
  end

  def __handle_event__(event, params, socket) do
    {options, _policies} = socket.view.__adaptive_live_view__()
    handle_declared(event, params, socket, options)
  end

  # Runs a batch of queued native events through the view's handle_event in one
  # turn of the LiveView process: one admission, one render and one diff for the
  # whole batch. Each event still runs at most once (see AdaptiveLiveView.Replays).
  # Lifecycle hooks attached after AdaptiveLiveView's do not see these events.
  defp replay_batch(events, socket) do
    case Governor.checkout(length(events)) do
      {:busy, budget} ->
        {:halt, %{adaptive: "busy", budget: budget}, socket}

      {:ok, ref, _budget} ->
        try do
          {results, socket} =
            Enum.map_reduce(events, socket, fn event, socket ->
              replay_one(event, socket)
            end)

          {:halt, %{results: results}, socket}
        after
          Governor.checkin(ref)
        end
    end
  end

  defp replay_one(%{"op_id" => op_id, "event" => event} = raw, socket)
       when is_binary(op_id) and byte_size(op_id) in 16..128 and is_binary(event) do
    key = {socket.assigns[:adaptive_scope], op_id}

    cond do
      socket.redirected != nil ->
        {%{op_id: op_id, status: "skipped"}, socket}

      AdaptiveLiveView.Replays.claim(key) == :duplicate ->
        {%{op_id: op_id, status: "duplicate"}, socket}

      true ->
        socket =
          case socket.view.handle_event(event, decode_params(raw), socket) do
            {:noreply, %Phoenix.LiveView.Socket{} = socket} -> socket
            {:reply, _reply, %Phoenix.LiveView.Socket{} = socket} -> socket
          end

        AdaptiveLiveView.Replays.done(key)
        {%{op_id: op_id, status: "done"}, socket}
    end
  end

  defp replay_one(raw, socket), do: {%{op_id: raw["op_id"], status: "invalid"}, socket}

  # Same decoding as Phoenix.LiveView.Channel for the event payload types that
  # are deferred: url-encoded form data merged with meta, or a value map.
  defp decode_params(%{"type" => "form", "value" => value} = raw) when is_binary(value) do
    params = Plug.Conn.Query.decode(value)

    case raw["meta"] do
      %{} = meta -> Map.merge(params, Map.delete(meta, "_adaptive_op"))
      _ -> params
    end
  end

  defp decode_params(%{"value" => %{} = value}), do: Map.delete(value, "_adaptive_op")
  defp decode_params(_raw), do: %{}

  # A native event the browser queued and now replays. It runs through the
  # application's own handle_event once, within the governor's budget.
  defp replay(_event, op_id, socket) do
    key = {socket.assigns[:adaptive_scope], op_id}

    case AdaptiveLiveView.Replays.claim(key) do
      :duplicate ->
        {:halt, %{adaptive: "duplicate"}, socket}

      :ok ->
        case Governor.checkout(1) do
          {:busy, budget} ->
            AdaptiveLiveView.Replays.release(key)
            {:halt, %{adaptive: "busy", budget: budget}, socket}

          {:ok, ref, _budget} ->
            state = socket.private[__MODULE__]

            socket =
              socket
              |> put_private(__MODULE__, %{state | replays: [{key, ref} | state.replays]})
              # Forces a render, so :after_render confirms the replay.
              |> assign(:__adaptive_replayed__, System.unique_integer())

            {:cont, socket}
        end
    end
  end

  @doc false
  # The replayed handle_event returned and its result was rendered.
  def __after_render__(socket) do
    case socket.private[__MODULE__] do
      %{replays: [_ | _] = replays} = state ->
        for {key, ref} <- replays do
          AdaptiveLiveView.Replays.done(key)
          Governor.checkin(ref)
        end

        put_private(socket, __MODULE__, %{state | replays: []})

      _state ->
        socket
    end
  end

  defp handle_declared(event, params, socket, options) do
    {_options, policies} = socket.view.__adaptive_live_view__()
    active? = active?(socket, options)

    case event do
      "adaptive:budget" when active? ->
        {:halt, Gateway.budget(options[:adapter], socket), socket}

      "adaptive:sync" when active? ->
        {:halt, Gateway.sync(options[:adapter], socket, policies, params), socket}

      "adaptive:" <> _event ->
        {:halt, %{error: "adaptive_disabled", budget: Governor.budget()}, socket}

      event ->
        case Map.get(policies, event) do
          %{mode: mode} when active? and mode in [:local_only, :deferred] ->
            {:halt, %{error: "adaptive_binding_required"}, socket}

          _other ->
            {:cont, socket}
        end
    end
  end

  @doc false
  def __handle_info__({Governor, budget}, socket) do
    state = socket.private[__MODULE__]

    if stale_budget?(state.budget, budget) do
      {:halt, socket}
    else
      {options, _policies} = socket.view.__adaptive_live_view__()

      socket =
        socket
        |> assign(:adaptive_budget, budget)
        |> put_private(
          __MODULE__,
          schedule_refresh(%{state | budget: budget}, 50 + :rand.uniform(450))
        )

      socket =
        if active?(socket, options),
          do: push_event(socket, "adaptive:capacity", budget),
          else: socket

      {:halt, socket}
    end
  end

  def __handle_info__({__MODULE__, :flush_refresh, ref}, socket) do
    state = socket.private[__MODULE__]

    state =
      cond do
        state.flush != ref -> state
        mode(socket) == :degraded -> %{state | flush: nil}
        true -> replay(%{state | flush: nil})
      end

    {:halt, put_private(socket, __MODULE__, state)}
  end

  def __handle_info__({__MODULE__, :flush_inbox, ref}, socket) do
    state = socket.private[__MODULE__]

    if state.inbox_flush == ref do
      # Re-delivered in their original order; marked so they pass through once.
      messages = Enum.reverse(state.inbox)
      Enum.each(messages, &send(self(), &1))

      state = %{
        state
        | inbox: [],
          inbox_flush: nil,
          replaying: Enum.reduce(messages, state.replaying, &MapSet.put(&2, &1))
      }

      {:halt, put_private(socket, __MODULE__, state)}
    else
      {:halt, socket}
    end
  end

  def __handle_info__(message, socket) do
    state = socket.private[__MODULE__]

    cond do
      MapSet.member?(state.replaying, message) ->
        {:cont,
         put_private(socket, __MODULE__, %{
           state
           | replaying: MapSet.delete(state.replaying, message)
         })}

      refresh_message?(socket, message) and (mode(socket) == :degraded or state.flush != nil) ->
        :telemetry.execute([:adaptive_live_view, :refresh, :paused], %{count: 1}, %{
          view: socket.view
        })

        {:halt,
         put_private(socket, __MODULE__, %{state | pending: MapSet.put(state.pending, message)})}

      coalescing?(socket) ->
        {:halt, put_private(socket, __MODULE__, hold(state, message))}

      true ->
        {:cont, socket}
    end
  end

  # While the node is degraded or recovering, messages to the view are held for
  # a short window, identical ones are delivered once, and the rest keep their
  # order. Ten identical "something changed" notifications then cost one
  # re-read instead of ten.
  defp coalescing?(socket) do
    {options, _policies} = socket.view.__adaptive_live_view__()
    options[:coalesce] != false and mode(socket) != :normal and active?(socket, options)
  end

  defp hold(state, message) do
    if message in state.inbox do
      :telemetry.execute([:adaptive_live_view, :message, :coalesced], %{count: 1}, %{})
      state
    else
      state = %{state | inbox: [message | state.inbox]}

      if state.inbox_flush do
        state
      else
        ref = make_ref()
        Process.send_after(self(), {__MODULE__, :flush_inbox, ref}, 100 + :rand.uniform(150))
        %{state | inbox_flush: ref}
      end
    end
  end

  defp active?(socket, options) do
    options[:only] == :all or Map.get(socket.assigns, :live_action) in options[:only]
  end

  defp stale_budget?(%{revision: current}, %{revision: next})
       when is_integer(current) and is_integer(next),
       do: next <= current

  defp stale_budget?(_current, _next), do: false

  defp refresh_message?(socket, message) do
    {options, _policies} = socket.view.__adaptive_live_view__()

    if active?(socket, options) do
      tag = if is_tuple(message) and tuple_size(message) > 0, do: elem(message, 0), else: message
      is_atom(tag) and tag in options[:pause_refresh]
    else
      false
    end
  end

  # Replays paused notifications through the governor's refresh budget, so a
  # recovery does not trigger every view's reread in the same instant.
  defp replay(state) do
    Enum.reduce_while(state.pending, state, fn message, state ->
      case Governor.admit_refresh() do
        :ok ->
          send(self(), message)

          {:cont,
           %{
             state
             | pending: MapSet.delete(state.pending, message),
               replaying: MapSet.put(state.replaying, message)
           }}

        {:busy, retry_ms} ->
          {:halt, schedule_refresh(state, retry_ms + :rand.uniform(max(retry_ms, 100)))}
      end
    end)
  end

  defp schedule_refresh(%{budget: %{mode: "degraded"}} = state, _delay), do: state
  defp schedule_refresh(%{flush: ref} = state, _delay) when ref != nil, do: state

  defp schedule_refresh(state, delay) do
    if MapSet.size(state.pending) > 0 do
      ref = make_ref()
      Process.send_after(self(), {__MODULE__, :flush_refresh, ref}, delay)
      %{state | flush: ref}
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
