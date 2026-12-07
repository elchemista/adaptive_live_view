defmodule AdaptiveLiveView.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    # The admission table belongs to this long-lived process, so permits and
    # the published budget survive a governor restart.
    AdaptiveLiveView.Governor.create_table()
    AdaptiveLiveView.Replays.create_table()

    children = [
      {Phoenix.PubSub, name: AdaptiveLiveView.PubSub},
      AdaptiveLiveView.Governor
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: AdaptiveLiveView.Supervisor)
  end
end
