# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.Test.CompensationProducer do
  @moduledoc """
  An evidence producer for the change-management criterion, whose check set
  carries a declared compensation in tests. It owns every `github:` scope.
  """

  @behaviour AshCompliance.Evidence.Producer

  @impl true
  def producer, do: "module:" <> inspect(__MODULE__)

  @impl true
  def evidence_controls, do: ["CC8.1"]

  @impl true
  def scope?(scope, _config), do: String.starts_with?(scope, "github:")

  @impl true
  def collect(config), do: {:ok, Keyword.get(config, :results, [])}
end
