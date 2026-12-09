# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.Evidence.Producer do
  @moduledoc """
  An evidence producer: something that reads a machine-readable source (a
  scanner's report, an endpoint agent's results log, a forge's API, a test
  run) and says, check by check, what passed and what failed, for the criteria
  it evidences.

  A producer only observes. `AshCompliance.Evidence.Runner` turns what it
  returns into evidence: one `AshCompliance.Ownership.Evidence.record/4`
  artifact per criterion and scope, collected under the producer's name, and a
  finding naming the producer when a production check failed. Adding a producer
  is implementing this behaviour and naming the module in the control file row
  it evidences (`"evidence_producer": "module:MyApp.Evidence.MyScanner"`).

  ## The contract

    * `c:producer/0` is the reference the control file row carries, usually
      `"module:" <> inspect(__MODULE__)`. The freshness evaluator only counts an
      artifact whose collector equals it.
    * `c:evidence_controls/0` is every criterion the producer may record for.
      It is what `AshCompliance.Ownership.Resolver.proves_producer/2` reads, so a
      row naming the producer for a criterion not listed here fails
      `mix ash_compliance.controls.check --require-producer-proof`. The runner
      records nothing for a criterion outside this list, whatever the checks say.
    * `c:collect/1` reads the source its configuration names and returns one
      `t:result/0` per scope (one cloud account, one endpoint fleet, one
      repository). It never writes. A source that cannot be read is
      `{:error, reason}`, and the runner records nothing.
    * `c:scope?/2`, optional, says whether a scope belongs to this producer, so
      configured. The runner expects a result from every declared production
      scope the producer owns, and treats one that reported nothing as a failure.
      A result for a scope the producer disowns never counts. A producer that
      does not implement it is expected to report no particular scope.

  ## Example

      defmodule MyApp.Evidence.BackupReport do
        @behaviour AshCompliance.Evidence.Producer

        @impl true
        def producer, do: "module:" <> inspect(__MODULE__)

        @impl true
        def evidence_controls, do: ["A1.2"]

        @impl true
        def scope?(scope, _config), do: String.starts_with?(scope, "backup:")

        @impl true
        def collect(config) do
          with {:ok, report} <- MyApp.Backups.read_report(config[:path]) do
            {:ok,
             [
               %{
                 scope: "backup:" <> report.vault,
                 collected_at: report.finished_at,
                 checks:
                   for job <- report.jobs do
                     %{
                       id: job.name,
                       status: if(job.ok?, do: :pass, else: :fail),
                       criteria: ["A1.2"]
                     }
                   end
               }
             ]}
          end
        end
      end
  """

  @typedoc """
  A compensation a failed check is offset by: the checks it rests on, and the
  date by which the decision to rely on it is reviewed. It never turns the
  failure into a pass; `AshCompliance.Evidence.Runner` evaluates it and records
  a `:compensated` check only while every named check passes and `review_by` has
  not passed.
  """
  @type compensation :: %{
          required(:checks) => [String.t()],
          required(:review_by) => Date.t(),
          optional(:reason) => String.t()
        }

  @typedoc """
  One check's outcome. Only `:pass` and `:fail` are evidence. A check with any
  other status (skipped, manual, errored) is dropped, so it can never make a
  criterion evidenced, and it never counts as compensating.

  A `:fail` check may carry a `:compensation` declaration. The runner evaluates
  it and records the check as `:compensated` while it holds. A producer never
  returns `:compensated`: it reports what it observed, and the runner derives
  the evidence status.
  """
  @type check :: %{
          required(:id) => String.t(),
          required(:status) => :pass | :fail | atom(),
          required(:criteria) => [String.t()],
          optional(:title) => String.t() | nil,
          optional(:resource) => String.t() | nil,
          optional(:detail) => String.t() | nil,
          optional(:compensation) => compensation()
        }

  @typedoc """
  What a producer saw in one scope. `scope` is stable across runs
  (`"aws:111122223333"`, `"endpoints:laptops"`, `"github:example/site"`): the
  runner decides its environment class from it, and files findings at it. A run
  returns each scope at most once. `collected_at` is when the source observed
  the checks (a scan's time), not when it was read. `source` is free-form
  provenance copied into each artifact.
  """
  @type result :: %{
          required(:scope) => String.t(),
          required(:checks) => [check()],
          required(:collected_at) => DateTime.t(),
          optional(:source) => map()
        }

  @doc "The collector name every artifact carries, as the control file spells it."
  @callback producer() :: String.t()

  @doc "The criteria this producer records evidence for."
  @callback evidence_controls() :: [String.t()]

  @doc "Reads the source named by `config` and returns one result per scope."
  @callback collect(config :: keyword()) :: {:ok, [result()]} | {:error, term()}

  @doc """
  Whether this producer, so configured, is the one that reports `scope`. The
  runner expects a result from every declared production scope the producer
  owns, and files a finding for each one missing. A result for a scope this
  returns `false` for is recorded as non-production.
  """
  @callback scope?(scope :: String.t(), config :: keyword()) :: boolean()

  @optional_callbacks scope?: 2
end
