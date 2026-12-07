defmodule AdaptiveDemoWeb.DemoSession do
  @moduledoc false

  import Plug.Conn

  alias AdaptiveDemo.Board

  def init(opts), do: opts

  def call(conn, _opts) do
    actor = get_session(conn, "demo_actor")

    if Board.authorized?(actor) do
      conn
    else
      put_actor(conn, Board.new_session())
    end
  end

  def put_actor(conn, actor) do
    conn
    |> configure_session(renew: true)
    |> put_session("demo_actor", actor)
    |> put_session("live_socket_id", socket_topic(actor))
  end

  def socket_topic(actor), do: "demo_sessions:" <> actor
end
