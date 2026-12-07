defmodule AdaptiveDemoWeb.SessionController do
  use AdaptiveDemoWeb, :controller

  alias AdaptiveDemo.Board
  alias AdaptiveDemoWeb.{DemoSession, Endpoint}

  def rotate(conn, _params) do
    previous = get_session(conn, "demo_actor")
    actor = Board.new_session(previous)
    Endpoint.broadcast(DemoSession.socket_topic(previous), "disconnect", %{})

    conn
    |> DemoSession.put_actor(actor)
    |> redirect(to: ~p"/")
  end
end
