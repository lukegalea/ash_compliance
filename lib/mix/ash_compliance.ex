# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule Mix.AshCompliance do
  @moduledoc false

  # What the OSCAL tasks start: the host's repo and the applications it
  # needs, not the host application. The tasks run inside the host, and
  # `app.start` would boot everything it supervises (its endpoint, Oban
  # queues, projectors) to import or export one document. The tasks require
  # `app.config` and call this.

  @doc "Runs `fun` with the configured repo started, starting it only if it is not."
  @spec with_repo((-> result)) :: result when result: term()
  def with_repo(fun) do
    repo = AshCompliance.repo()
    {:ok, _apps} = Application.ensure_all_started(:ash_postgres)

    case Ecto.Migrator.with_repo(repo, fn _repo -> fun.() end) do
      {:ok, result, _started} -> result
      {:error, reason} -> Mix.raise("could not start #{inspect(repo)}: #{inspect(reason)}")
    end
  end
end
