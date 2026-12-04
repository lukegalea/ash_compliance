# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.Test.UnscopedProducer do
  @moduledoc """
  An evidence producer without `scope?/2`: it is expected to report no
  particular scope. `collect/1` returns `{:ok, config[:results]}`.
  """

  @behaviour AshCompliance.Evidence.Producer

  @impl true
  def producer, do: "module:" <> inspect(__MODULE__)

  @impl true
  def evidence_controls, do: ["CC7.1"]

  @impl true
  def collect(config), do: {:ok, Keyword.get(config, :results, [])}
end
