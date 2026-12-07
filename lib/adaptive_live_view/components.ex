defmodule AdaptiveLiveView.Components do
  @moduledoc "HEEx integration for the shared AdaptiveLiveView hook."

  use Phoenix.Component

  attr(:id, :string, required: true)
  attr(:view, :atom, required: true)
  attr(:scope, :string, required: true)
  attr(:state, :map, required: true)
  attr(:budget, :map, default: nil)
  attr(:rest, :global)
  slot(:inner_block, required: true)

  @doc "Renders the adaptive region with its server-declared policies and canonical state."
  def adaptive_region(assigns) do
    ~H"""
    <section
      {@rest}
      id={@id}
      phx-hook="AdaptiveLiveView"
      phx-update="ignore"
      data-adaptive-scope={@scope}
      data-adaptive-manifest={json(AdaptiveLiveView.manifest(@view))}
      data-adaptive-state={json(@state)}
      data-adaptive-budget={@budget && json(@budget)}
    >
      {render_slot(@inner_block)}
    </section>
    """
  end

  defp json(value), do: Phoenix.json_library().encode!(value)
end
