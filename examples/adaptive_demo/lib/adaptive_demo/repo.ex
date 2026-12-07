defmodule AdaptiveDemo.Repo do
  use Ecto.Repo,
    otp_app: :adaptive_demo,
    adapter: Ecto.Adapters.SQLite3
end
