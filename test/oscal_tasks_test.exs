# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.OscalTasksTest do
  @moduledoc """
  The OSCAL mix tasks run inside the host application, so they start only
  what they use: the host's config and its repo. Requiring `app.start` would
  boot everything the host supervises (endpoints, Oban queues, projectors)
  to import one document.

  `async: false`: the tasks report through `Mix.shell/0`, which is global.
  """

  use AshCompliance.DataCase, async: false

  alias Mix.Tasks.AshCompliance.{ExportOscal, ImportOscal}

  setup do
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(shell) end)
  end

  test "both tasks load the config, not the host application" do
    assert Mix.Task.requirements(ImportOscal) == ["app.config"]
    assert Mix.Task.requirements(ExportOscal) == ["app.config"]
  end

  test "a catalog imported by the task exports through the task" do
    tmp_dir = Path.join(System.tmp_dir!(), "oscal_tasks_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf!(tmp_dir) end)

    title = "Task catalog " <> AshCompliance.Support.unique()
    org = Ecto.UUID.generate()
    source = Path.join(tmp_dir, "catalog.json")
    target = Path.join(tmp_dir, "exported.json")

    File.write!(
      source,
      Jason.encode!(%{
        "uuid" => "task-catalog",
        "metadata" => %{"title" => title, "version" => "1.0"},
        "groups" => [
          %{
            "id" => "kyc",
            "title" => "Know Your Customer",
            "controls" => [%{"id" => "kyc.review", "title" => "Recorded review"}]
          }
        ]
      })
    )

    ImportOscal.run([source, "--type", "catalog", "--org", org])

    assert_received {:mix_shell, :info, ["imported catalog " <> imported]}
    [^title, id] = Regex.run(~r/^(.*) \(([0-9a-f-]{36})\)$/, imported, capture: :all_but_first)

    ExportOscal.run(["--type", "catalog", "--id", id, "--to", target])

    assert %{"metadata" => %{"title" => ^title}} =
             target |> File.read!() |> Jason.decode!()
  end
end
