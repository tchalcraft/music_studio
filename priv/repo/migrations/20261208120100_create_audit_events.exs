defmodule MusicStudio.Repo.Migrations.CreateAuditEvents do
  use Ecto.Migration

  def up do
    create table(:audit_events, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :occurred_at, :utc_datetime_usec, null: false
      add :actor, :text, null: false
      add :action, :text, null: false
      add :subject_type, :text, null: false
      add :subject_id, :uuid
      add :changes, :map, null: false, default: %{}
      add :reason, :text
      add :request_id, :text
    end

    create index(:audit_events, [:subject_type, :subject_id])
    create index(:audit_events, [:occurred_at])

    execute """
    CREATE FUNCTION audit_events_append_only() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      RAISE EXCEPTION 'audit_events is append-only';
    END
    $$;
    """

    execute """
    CREATE TRIGGER audit_events_no_update_delete
    BEFORE UPDATE OR DELETE ON audit_events
    FOR EACH ROW EXECUTE FUNCTION audit_events_append_only();
    """

    # Row-level triggers don't fire for TRUNCATE; it needs its own statement-level trigger.
    execute """
    CREATE TRIGGER audit_events_no_truncate
    BEFORE TRUNCATE ON audit_events
    FOR EACH STATEMENT EXECUTE FUNCTION audit_events_append_only();
    """
  end

  def down do
    # Dropping the table drops both triggers; only then can the function go.
    drop table(:audit_events)
    execute "DROP FUNCTION IF EXISTS audit_events_append_only()"
  end
end
