defmodule AdaptiveLiveView.Components do
  @moduledoc """
  HEEx integration for the shared AdaptiveLiveView hook.

  The browser runtime contains no user-facing text. It exposes state as data
  attributes that CSS can turn into icons: `data-mode`, `data-status` and
  `data-storage` on the region, `data-mode` on `[data-adaptive-mode]`,
  `data-status` and `data-reason` on `[data-adaptive-status]`, and
  `data-reason` on `[data-adaptive-error]`. Text comes from the `labels`
  attribute, so it can be translated with Gettext.
  """

  use Phoenix.Component

  @default_labels %{
    # Modes, shown in [data-adaptive-mode]
    "normal" => "Online",
    "degraded" => "Limited",
    "recovery" => "Reconnecting",
    "offline" => "Offline",
    # Statuses, shown in [data-adaptive-status]
    "ready" => "",
    "saving" => "Saving on this device…",
    "saved" => "Saved on this device",
    "saved_memory" => "Saved in this tab",
    "sending" => "Sending",
    "confirmed" => "Confirmed",
    "queued" => "{count} waiting to be sent",
    # Reasons, shown in [data-adaptive-status] and [data-adaptive-error]
    "required" => "Fill in this field.",
    "too_long" => "Use at most {max} characters.",
    "unauthorized" => "Your session has expired. Sign in again to sync.",
    "conflict" => "The value changed on the server. Check it and try again.",
    "rejected" => "The change was rejected. Check the value and try again.",
    "storage" => "Could not save on this device.",
    "sync_storage" => "Could not update the local journal. It will be retried.",
    "server_only_offline" => "This action needs a connection."
  }

  @doc """
  Returns the default English labels, keyed by mode, status and reason code.

  A reason returned by your adapter (for example `"invalid_text"`) is looked up
  by the same key; unknown reasons fall back to the operation status.
  Parameters use `{name}` placeholders (not `%{name}`), so a translated
  string can go through Gettext unchanged.
  """
  def default_labels, do: @default_labels

  attr(:id, :string, required: true)
  attr(:view, :atom, required: true)
  attr(:scope, :string, required: true)
  attr(:state, :map, required: true)
  attr(:budget, :map, default: nil)

  attr(:labels, :any,
    default: %{},
    doc: "Map of label overrides merged over `default_labels/0`. Pass `false` to render no text."
  )

  attr(:rest, :global)
  slot(:inner_block, required: true)

  @doc "Renders the adaptive region with its server-declared policies and canonical state."
  def adaptive_region(assigns) do
    assigns = put_state_payload(assigns, :state, assigns.state)

    ~H"""
    <section
      {@rest}
      id={@id}
      phx-hook="AdaptiveLiveView"
      data-adaptive-scope={@scope}
      data-adaptive-manifest={json(AdaptiveLiveView.manifest(@view))}
      data-adaptive-state={json(@__adaptive_state__)}
      data-adaptive-patch={@__adaptive_patch__ && json(@__adaptive_patch__)}
      data-adaptive-budget={@budget && json(@budget)}
      data-adaptive-labels={labels(@labels)}
    >
      {render_slot(@inner_block)}
    </section>
    """
  end

  @doc false
  # Wraps a LiveView's rendered template when the view uses AdaptiveLiveView.
  def __root__(view, assigns, inner) do
    {options, _policies} = view.__adaptive_live_view__()

    if options[:only] == :all or Map.get(assigns, :live_action) in options[:only],
      do: root(view, options, assigns, inner),
      else: inner
  end

  defp root(view, options, assigns, inner) do
    labels =
      case options[:labels] do
        false -> false
        function when is_atom(function) -> apply(view, function, [])
        labels -> labels
      end

    state_key = options[:state]

    # The derived keys never live in the socket, so `assign/3` would mark them
    # changed on every render: their change flags are set by hand instead.
    # Labels are rendered with the first render (and after a reconnect).
    assigns =
      assigns
      |> Map.merge(%{
        __adaptive_view__: view,
        __adaptive_labels__: labels,
        __adaptive_inner__: inner
      })
      |> Map.put_new(:adaptive_budget, nil)
      |> Map.put_new(:adaptive_scope, nil)
      |> Map.put(:__adaptive_defer__, defer_config(options))
      |> mark_changed([:__adaptive_inner__])

    assigns =
      if state_key,
        do: put_state_payload(assigns, state_key, Map.fetch!(assigns, state_key)),
        else: Map.merge(assigns, %{__adaptive_state__: nil, __adaptive_patch__: nil})

    ~H"""
    <div
      id={root_id(@__adaptive_view__)}
      phx-hook="AdaptiveLiveView"
      data-adaptive-scope={@adaptive_scope}
      data-adaptive-manifest={json(AdaptiveLiveView.manifest(@__adaptive_view__))}
      data-adaptive-state={@__adaptive_state__ && json(@__adaptive_state__)}
      data-adaptive-patch={@__adaptive_patch__ && json(@__adaptive_patch__)}
      data-adaptive-budget={@adaptive_budget && json(@adaptive_budget)}
      data-adaptive-labels={labels(@__adaptive_labels__)}
      data-adaptive-defer={@__adaptive_defer__ && json(@__adaptive_defer__)}
    >
      {@__adaptive_inner__}
    </div>
    """
  end

  # The full state goes out with the first render (and after a reconnect).
  # Afterwards a change of the state assign sends only a JSON Patch between the
  # previously rendered value, which LiveView keeps in `__changed__`, and the
  # new one. The browser applies it when `from` matches its version and asks
  # for the full state otherwise.
  defp put_state_payload(assigns, source_key, state) do
    assigns = Map.merge(assigns, %{__adaptive_state__: state, __adaptive_patch__: nil})

    case assigns.__changed__ do
      nil ->
        assigns

      changed ->
        case Map.fetch(changed, source_key) do
          :error ->
            assigns

          {:ok, previous} ->
            case patch(previous, state) do
              nil ->
                mark_changed(assigns, [:__adaptive_state__, :__adaptive_patch__])

              patch ->
                assigns
                |> Map.put(:__adaptive_patch__, patch)
                |> mark_changed([:__adaptive_patch__])
            end
        end
    end
  end

  @doc false
  def patch(previous, state) when is_map(previous) and is_map(state) do
    with from when is_integer(from) <- version(previous),
         to when is_integer(to) <- version(state) do
      %{from: from, to: to, ops: AdaptiveLiveView.Patch.diff(previous, state)}
    else
      _missing -> nil
    end
  end

  def patch(_previous, _state), do: nil

  defp version(%{version: version}), do: version
  defp version(%{"version" => version}), do: version
  defp version(_state), do: nil

  defp mark_changed(%{__changed__: nil} = assigns, _keys), do: assigns

  defp mark_changed(%{__changed__: changed} = assigns, keys),
    do: %{assigns | __changed__: Map.merge(changed, Map.new(keys, &{&1, true}))}

  defp defer_config(options) do
    case options[:defer] do
      false -> nil
      :all -> %{events: "all", except: options[:except]}
      events -> %{events: events, except: options[:except]}
    end
  end

  defp root_id(view),
    do: "adaptive-" <> (view |> inspect() |> String.replace(~r/[^A-Za-z0-9]+/, "-"))

  defp labels(false), do: json(%{})
  defp labels(labels) when is_map(labels), do: json(Map.merge(@default_labels, stringify(labels)))

  defp labels(other),
    do: raise(ArgumentError, "labels must be a map or false, got: #{inspect(other)}")

  defp stringify(labels), do: Map.new(labels, fn {key, value} -> {to_string(key), value} end)

  # Phoenix apps configure Jason by default; Elixir 1.18+ ships `JSON` as a fallback.
  defp json(value) do
    library = Phoenix.json_library()

    if Code.ensure_loaded?(library) or not Code.ensure_loaded?(JSON),
      do: library.encode!(value),
      else: JSON.encode!(value)
  end
end
