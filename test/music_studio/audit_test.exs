defmodule MusicStudio.AuditTest do
  use MusicStudio.DataCase, async: true

  alias Ecto.Multi
  alias MusicStudio.Audit
  alias MusicStudio.Audit.Event

  @attrs %{
    actor: "admin:tristan",
    action: "invoice.void",
    subject_type: "invoice",
    subject_id: UUIDv7.generate(),
    changes: %{"status" => ["open", "void"]},
    reason: "Duplicate"
  }

  test "record!/1 stores an event stamped with occurred_at" do
    event = Audit.record!(@attrs)
    assert %Event{actor: "admin:tristan", action: "invoice.void"} = event
    assert %DateTime{} = event.occurred_at
  end

  test "rejects an actor outside the known kinds" do
    assert_raise Ecto.InvalidChangesetError, fn -> Audit.record!(%{@attrs | actor: "bob"}) end
  end

  test "rows can't be updated through the Repo" do
    event = Audit.record!(@attrs)

    assert_raise Postgrex.Error, ~r/append-only/, fn ->
      event |> Ecto.Changeset.change(reason: "edited") |> Repo.update()
    end
  end

  test "rows can't be deleted through the Repo" do
    event = Audit.record!(@attrs)

    assert_raise Postgrex.Error, ~r/append-only/, fn -> Repo.delete(event) end
  end

  test "the audit row commits and rolls back with its Multi" do
    rollback =
      Multi.new()
      |> Audit.record(:audit, @attrs)
      |> Multi.run(:boom, fn _repo, _ -> {:error, :nope} end)
      |> Repo.transaction()

    assert {:error, :boom, :nope, _} = rollback
    assert Repo.aggregate(Event, :count) == 0

    assert {:ok, %{audit: %Event{}}} =
             Multi.new() |> Audit.record(:audit, @attrs) |> Repo.transaction()
  end

  test "a function builds attrs from earlier Multi results" do
    {:ok, %{audit: event}} =
      Multi.new()
      |> Multi.put(:subject_id, @attrs.subject_id)
      |> Audit.record(:audit, fn %{subject_id: id} -> %{@attrs | subject_id: id} end)
      |> Repo.transaction()

    assert event.subject_id == @attrs.subject_id
  end
end
