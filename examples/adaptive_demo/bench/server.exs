Code.require_file("metrics.ex", __DIR__)

defmodule AdaptiveDemo.Bench.Endpoint do
  @moduledoc false
  import Plug.Conn

  alias AdaptiveDemo.Bench.Metrics

  def init(args), do: args

  def call(conn, _args) do
    result =
      case {conn.method, conn.request_path} do
        {"GET", "/snapshot"} -> Metrics.request(:snapshot)
        {"GET", "/footprint"} -> Metrics.request(:footprint)
        {"GET", "/capacity"} -> AdaptiveLiveView.Governor.budget()
        {"GET", "/diagnostics"} -> diagnostics()
        {"POST", "/phase/start"} -> Metrics.request(:phase_start)
        {"POST", "/phase/finish"} -> Metrics.request(:phase_finish)
        {"POST", "/pressure/start"} -> start_pressure(conn)
        {"POST", "/pressure/stop"} -> Metrics.request(:stop_pressure)
        _ -> :not_found
      end

    case result do
      :not_found -> json(conn, 404, %{error: "not_found"})
      {:error, error} -> json(conn, 422, %{error: error})
      response -> json(conn, 200, response)
    end
  end

  defp start_pressure(conn) do
    params = fetch_query_params(conn).query_params

    with {workers, ""} when workers in 1..128 <- Integer.parse(Map.get(params, "workers", "32")),
         {duration, ""} when duration in 1..60_000 <-
           Integer.parse(Map.get(params, "duration_ms", "4000")) do
      Metrics.request({:pressure, workers, duration})
    else
      _ -> {:error, "invalid_pressure_parameters"}
    end
  end

  defp diagnostics do
    Map.update!(AdaptiveLiveView.Governor.diagnostics(), :limits, fn limits ->
      Map.new(limits, fn {mode, values} -> {mode, Map.new(values)} end)
    end)
  end

  defp json(conn, status, data) do
    conn
    |> put_resp_content_type("application/json")
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(status, Jason.encode!(data))
  end
end

Logger.configure(level: :warning)

endpoint = Application.fetch_env!(:adaptive_demo, AdaptiveDemoWeb.Endpoint)
http = endpoint |> Keyword.fetch!(:http) |> Keyword.put(:ip, {127, 0, 0, 1})
port = Keyword.fetch!(http, :port)

Application.put_env(
  :adaptive_demo,
  AdaptiveDemoWeb.Endpoint,
  Keyword.merge(endpoint,
    http: http,
    server: true,
    code_reloader: false,
    watchers: [],
    live_reload: []
  )
)

database =
  System.get_env("ADAPTIVE_DEMO_DATABASE") ||
    Path.expand("tmp/adaptive_bench_#{System.pid()}.db")

File.mkdir_p!(Path.dirname(database))
repo = Application.fetch_env!(:adaptive_demo, AdaptiveDemo.Repo)

Application.put_env(
  :adaptive_demo,
  AdaptiveDemo.Repo,
  Keyword.merge(repo, database: database, log: false)
)

# Keep the fixture local. An independent listener excludes profiling traffic from the Phoenix socket.
metrics_port = String.to_integer(System.get_env("ADAPTIVE_BENCH_METRICS_PORT", "4122"))
sample_ms = String.to_integer(System.get_env("ADAPTIVE_BENCH_SAMPLE_MS", "100"))
true = sample_ms >= 10

{:ok, _apps} = Application.ensure_all_started(:adaptive_demo)
{:ok, _, _} = Ecto.Migrator.with_repo(AdaptiveDemo.Repo, &Ecto.Migrator.run(&1, :up, all: true))

children = [
  {AdaptiveDemo.Bench.Metrics, sample_ms},
  {Bandit, plug: AdaptiveDemo.Bench.Endpoint, ip: {127, 0, 0, 1}, port: metrics_port}
]

{:ok, supervisor} = Supervisor.start_link(children, strategy: :one_for_one)
Process.unlink(supervisor)

IO.puts(
  "Demo http://127.0.0.1:#{port} | Profiling http://127.0.0.1:#{metrics_port} | #{database}"
)
