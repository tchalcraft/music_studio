defmodule MusicStudio.Audit do
  @moduledoc """
  Append-only audit trail for billing (CRA/audit record). Unlike `MusicStudio.Analytics`,
  recording is **required**: `record/3` joins the caller's `Ecto.Multi`, so the audit row
  and the change it describes commit or roll back together. A database trigger rejects
  UPDATE/DELETE on `audit_events`.

  Actors: `"admin:<username>"`, `"system:<Worker>"`, `"stripe"`, `"resend"`, `"customer"`.
  """
  alias Ecto.Multi
  alias MusicStudio.Audit.Event
  alias MusicStudio.Repo

  @spec record(Multi.t(), atom(), map() | (map() -> map())) :: Multi.t()
  def record(%Multi{} = multi, name, attrs_fun) when is_function(attrs_fun, 1) do
    Multi.insert(multi, name, fn changes -> Event.changeset(attrs_fun.(changes)) end)
  end

  def record(%Multi{} = multi, name, attrs) when is_map(attrs) do
    Multi.insert(multi, name, Event.changeset(attrs))
  end

  @spec record!(map()) :: Event.t()
  def record!(attrs), do: attrs |> Event.changeset() |> Repo.insert!()
end
