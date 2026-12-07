defmodule AdaptiveDemoWeb.Router do
  use AdaptiveDemoWeb, :router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {AdaptiveDemoWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug AdaptiveDemoWeb.DemoSession
  end

  scope "/", AdaptiveDemoWeb do
    pipe_through :browser

    post "/demo-session", SessionController, :rotate
    live "/", BoardLive, :adaptive
    live "/baseline", BoardLive, :baseline
  end
end
