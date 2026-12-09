defmodule MusicStudio.Audit.Event do
  @moduledoc "One immutable audit record: who did what to which billing subject, and why."
  use MusicStudio.Schema
  import Ecto.Changeset

  @actor_format ~r/^(admin|system|stripe|resend|customer)(:.+)?$/

  schema "audit_events" do
    field :occurred_at, :utc_datetime_usec
    field :actor, :string
    field :action, :string
    field :subject_type, :string
    field :subject_id, UUIDv7
    field :changes, :map, default: %{}
    field :reason, :string
    field :request_id, :string
  end

  @doc false
  def changeset(attrs) do
    %__MODULE__{}
    |> cast(attrs, [:actor, :action, :subject_type, :subject_id, :changes, :reason, :request_id])
    |> put_change(:occurred_at, DateTime.utc_now())
    |> validate_required([:actor, :action, :subject_type])
    |> validate_format(:actor, @actor_format)
  end
end
