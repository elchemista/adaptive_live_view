defmodule AdaptiveDemo.Repo.Migrations.CreateDemoState do
  use Ecto.Migration

  def change do
    create table(:demo_sessions, primary_key: false) do
      add :id, :string, primary_key: true
      add :active, :boolean, null: false, default: true
      add :profile, :string, null: false, default: "Guest"
      add :liked, :boolean, null: false, default: false
    end

    create table(:demo_revisions, primary_key: false) do
      add :id, :integer, primary_key: true
      add :version, :integer, null: false, default: 0
    end

    execute "INSERT INTO demo_revisions (id) VALUES (1)", "DELETE FROM demo_revisions"

    create table(:demo_operations, primary_key: false) do
      add :actor, :string, primary_key: true
      add :op_id, :string, primary_key: true
      add :fingerprint, :binary, null: false
      add :status, :string, null: false
      add :reason, :string
    end

    create table(:demo_messages) do
      add :actor, :string, null: false
      add :op_id, :string, null: false
      add :body, :string, null: false
    end

    create unique_index(:demo_messages, [:actor, :op_id])
  end
end
