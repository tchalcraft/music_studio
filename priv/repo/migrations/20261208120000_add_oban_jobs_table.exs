defmodule MusicStudio.Repo.Migrations.AddObanJobsTable do
  use Ecto.Migration

  def up, do: Oban.Migration.up(version: 14)

  # Roll all the way back regardless of the version migrated up to.
  def down, do: Oban.Migration.down(version: 1)
end
