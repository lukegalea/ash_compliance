# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.Test.ScriptedProducer do
  @moduledoc """
  An evidence producer whose `collect/1` returns what its configuration says:
  `:collect`, a zero-arity function, or else `{:ok, config[:results]}`. It owns
  every `cloud:` scope.
  """

  @behaviour AshCompliance.Evidence.Producer

  @impl true
  def producer, do: "module:" <> inspect(__MODULE__)

  @impl true
  def evidence_controls, do: ["CC6.6", "A1.2"]

  @impl true
  def scope?(scope, _config), do: String.starts_with?(scope, "cloud:")

  @impl true
  def collect(config) do
    case Keyword.fetch(config, :collect) do
      {:ok, fun} -> fun.()
      :error -> {:ok, Keyword.get(config, :results, [])}
    end
  end
end
