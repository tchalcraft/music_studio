defmodule MusicStudio.ObanSetupTest do
  use MusicStudio.DataCase, async: true

  defmodule EchoWorker do
    use Oban.Worker, queue: :default
    @impl Oban.Worker
    def perform(%Oban.Job{args: %{"n" => n}}), do: {:ok, n}
  end

  test "Oban uses the app repo, the in-node notifier and the small queues" do
    conf = Oban.config()
    assert conf.repo == MusicStudio.Repo
    assert {Oban.Notifiers.PG, _opts} = conf.notifier
    assert conf.testing == :manual

    configured = Application.fetch_env!(:music_studio, Oban)
    assert configured[:queues] == [default: 2, mailers: 1]
    assert configured[:insert_trigger] == false
  end

  test "jobs persist to oban_jobs and run on demand" do
    {:ok, _job} = %{n: 7} |> EchoWorker.new() |> Oban.insert()
    assert_enqueued(worker: EchoWorker, args: %{n: 7})
    assert {:ok, 7} = perform_job(EchoWorker, %{n: 7})
  end
end
