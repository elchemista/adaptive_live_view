alias AdaptiveDemo.{Board, Repo}

Logger.configure(level: :warning)

# Run against a dedicated development database. The matching profile excludes migrations.
{:ok, _, _} = Ecto.Migrator.with_repo(Repo, &Ecto.Migrator.run(&1, :up, all: true, log: false))
actor = Board.new_session()
operations = String.to_integer(System.get_env("ADAPTIVE_BENCH_PROFILE_OPS", "100"))
true = operations > 0

for index <- 1..operations do
  operation = %{
    op_id: Ecto.UUID.generate(),
    action: "save_profile",
    target_id: "default",
    payload: %{"value" => "Profilo #{index}"},
    base_version: index - 1,
    schema_version: 1
  }

  {:committed, nil} = Board.apply_operation(actor, operation)
end

%{profile: profile} = Board.state(actor)
IO.puts("Operazioni profilate #{operations}. Valore finale #{profile}.")
