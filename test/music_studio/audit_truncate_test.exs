defmodule MusicStudio.AuditTruncateTest do
  # TRUNCATE takes an ACCESS EXCLUSIVE lock, which would stall concurrent async tests.
  use MusicStudio.DataCase, async: false

  test "TRUNCATE can't wipe the append-only audit log" do
    assert {:error, %Postgrex.Error{} = error} =
             Ecto.Adapters.SQL.query(Repo, "TRUNCATE audit_events")

    assert Exception.message(error) =~ ~r/append-only/
  end
end
