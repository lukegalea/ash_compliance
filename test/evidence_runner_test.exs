# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.EvidenceRunnerTest do
  @moduledoc """
  A producer's results recorded as evidence: one artifact per criterion and
  scope; a failed production check is an open failure until a clean run
  resolves it; a declared production scope that reports nothing is a failure;
  and nothing a producer returns that is not production, not its own, not a
  pass or fail, or not readable ever counts. Unknown never passes.
  """

  use AshCompliance.DataCase, async: false

  import AshCompliance.Test.OwnershipFixtures, only: [row: 2, tmp_file: 2]

  alias AshCompliance.Domain
  alias AshCompliance.Evidence.Runner
  alias AshCompliance.Ownership.{Evidence, Freshness, Sweep}
  alias AshCompliance.Test.{CompensationProducer, ScriptedProducer, UnscopedProducer}

  @prod "cloud:prod"
  @other "cloud:sandbox"
  @github "github:site"
  @cc81 "CC8.1"
  @dependencies ~w(status_checks_required force_push_blocked deletion_blocked)
  @review_by ~D[2027-03-04]
  @day1 ~U[2026-12-03 06:00:00.000000Z]
  @day2 ~U[2026-12-04 06:00:00.000000Z]
  @after_review ~U[2027-03-05 06:00:00.000000Z]

  setup do
    %{org: Ecto.UUID.generate()}
  end

  defp check(id, status, criteria), do: %{id: id, status: status, criteria: criteria}

  defp result(scope, checks, at), do: %{scope: scope, checks: checks, collected_at: at}

  defp run(org, results, opts) do
    Runner.run(
      ScriptedProducer,
      org,
      Keyword.merge([config: [results: results], production_scopes: [@prod]], opts)
    )
  end

  defp freshness(org, criterion, now, producer \\ ScriptedProducer, overrides \\ %{}) do
    {:ok, artifacts} = Evidence.for_control(org, criterion)
    {:ok, findings} = AshCompliance.Domain.findings_for_organization(org, authorize?: false)
    failing = findings |> Freshness.failing() |> Map.get(criterion, [])

    row =
      row(
        criterion,
        Map.merge(%{"evidence_producer" => producer.producer()}, overrides)
      )

    Freshness.evaluate_row(criterion, row, artifacts, now, failing)
  end

  defp compensation(opts) do
    %{
      checks: Keyword.get(opts, :checks, @dependencies),
      review_by: Keyword.get(opts, :review_by, @review_by),
      reason: Keyword.get(opts, :reason, "One maintainer")
    }
  end

  defp compensated(id, criteria, opts \\ []) do
    declaration = Keyword.get_lazy(opts, :compensation, fn -> compensation(opts) end)
    check = check(id, Keyword.get(opts, :status, :fail), criteria)
    Map.put(check, :compensation, declaration)
  end

  defp dependencies(statuses) do
    Enum.flat_map(@dependencies, fn id ->
      case Map.get(statuses, id, :pass) do
        :missing -> []
        status -> [check(id, status, [@cc81])]
      end
    end)
  end

  defp compensating_results(statuses \\ %{}, opts \\ []) do
    checks =
      dependencies(statuses) ++ [compensated("review_required", [@cc81], opts)]

    [result(@github, checks, Keyword.get(opts, :at, @day1))]
  end

  defp run_compensation(org, results, opts) do
    Runner.run(
      CompensationProducer,
      org,
      Keyword.merge([config: [results: results], production_scopes: [@github]], opts)
    )
  end

  defp cc81_file(frequency) do
    row =
      row(@cc81, %{
        "evidence_producer" => CompensationProducer.producer(),
        "frequency" => frequency
      })

    tmp_file("controls.json", Jason.encode!(%{"criteria" => [row]}))
  end

  defp sweep_cc81(org, now, frequency \\ "daily") do
    {:ok, results} =
      Sweep.run(org, controls_file: cc81_file(frequency), now: now)

    {Enum.find(results, &(&1.criterion == @cc81)), freshness_finding(org, @cc81)}
  end

  defp freshness_finding(org, control) do
    org
    |> then(&Domain.findings_for_organization!(&1, authorize?: false))
    |> Enum.find(&(&1.control_id == control and &1.subject_type == "evidence_freshness"))
  end

  defp artifact_body(org, criterion) do
    org
    |> artifacts(criterion)
    |> hd()
    |> Map.fetch!(:content)
    |> Jason.decode!()
  end

  defp findings(org) do
    {:ok, findings} = AshCompliance.Domain.findings_for_organization(org, authorize?: false)
    Enum.filter(findings, &(&1.subject_type == Runner.subject_type()))
  end

  defp open_findings(org), do: Enum.filter(findings(org), &is_nil(&1.resolved_at))

  defp artifacts(org, criterion) do
    {:ok, artifacts} = Evidence.for_control(org, criterion)
    artifacts
  end

  test "a failed production check opens one finding and a clean run resolves it", %{org: org} do
    day1 = [
      result(
        @prod,
        [
          check("net-1", :pass, ["CC6.6"]),
          check("net-2", :pass, ["CC6.6"]),
          check("backup-1", :pass, ["A1.2"]),
          check("backup-2", :fail, ["A1.2"])
        ],
        @day1
      ),
      result(@other, [check("net-1", :fail, ["CC6.6"])], @day1)
    ]

    assert {:ok, recorded} = run(org, day1, now: @day1)

    assert Enum.sort(
             Enum.map(
               recorded,
               &{&1.criterion, &1.scope, &1.environment_class, &1.passed, &1.failed}
             )
           ) ==
             Enum.sort([
               {"CC6.6", @prod, :production, 2, 0},
               {"A1.2", @prod, :production, 1, 1},
               {"CC6.6", @other, :non_production, 0, 1}
             ])

    cc66 = artifacts(org, "CC6.6")
    assert length(cc66) == 2
    assert Enum.all?(cc66, &(&1.collector == ScriptedProducer.producer() and &1.method == :test))
    assert Enum.all?(cc66, &(Evidence.verify(&1) == :ok))

    body = cc66 |> Enum.find(&(&1.subject_id == @prod)) |> Map.fetch!(:content) |> Jason.decode!()
    assert body["scope"] == @prod and body["passed"] == 2 and body["failed"] == 0
    assert body["environment_class"] == "production"
    assert length(body["checks"]) == 2

    assert %{state: :evidenced} = freshness(org, "CC6.6", @day1)
    assert %{state: :unknown, reason: :open_failure} = freshness(org, "A1.2", @day1)

    assert [finding] = open_findings(org)
    assert {finding.control_id, finding.subject_id} == {"A1.2", @prod}
    assert finding.status == :noncompliant
    assert finding.gap == Runner.check_failed_gap()
    assert finding.producer == ScriptedProducer.producer()
    assert finding.explanation =~ "backup-2"
    assert finding.first_seen_at == @day1

    # The failure persists into the next run: still one finding, first seen on day 1.
    assert {:ok, _} = run(org, day1, now: @day2)
    assert [again] = open_findings(org)
    assert again.id == finding.id and again.first_seen_at == @day1

    # A clean run resolves it, and the criterion is evidenced again.
    day3 = ~U[2026-12-05 06:00:00.000000Z]

    clean = [
      result(
        @prod,
        [check("backup-1", :pass, ["A1.2"]), check("backup-2", :pass, ["A1.2"])],
        day3
      )
    ]

    assert {:ok, _} = run(org, clean, now: day3)

    assert open_findings(org) == []
    assert [%{resolved_at: ^day3}] = findings(org)
    assert %{state: :evidenced} = freshness(org, "A1.2", day3)
  end

  test "a declared production scope that reports nothing opens a finding per criterion",
       %{org: org} do
    absent = "cloud:dr"

    clean = [
      result(@prod, [check("net-1", :pass, ["CC6.6"]), check("bk", :pass, ["A1.2"])], @day1)
    ]

    assert {:ok, _} = run(org, clean, production_scopes: [@prod, absent], now: @day1)

    missing = open_findings(org)

    assert missing |> Enum.map(&{&1.control_id, &1.subject_id}) |> Enum.sort() ==
             [{"A1.2", absent}, {"CC6.6", absent}]

    assert Enum.all?(missing, &(&1.gap == Runner.scope_missing_gap()))
    # The scope that did report cannot keep the criterion evidenced on its own.
    assert %{state: :unknown, reason: :open_failure} = freshness(org, "CC6.6", @day1)
    assert %{state: :unknown, reason: :open_failure} = freshness(org, "A1.2", @day1)

    # The scope reports again with network checks only: its CC6.6 finding is
    # resolved by those checks, its A1.2 finding by the scope having reported.
    back = clean ++ [result(absent, [check("net-1", :pass, ["CC6.6"])], @day2)]
    assert {:ok, recorded} = run(org, back, production_scopes: [@prod, absent], now: @day2)

    assert {"CC6.6", absent} in Enum.map(recorded, &{&1.criterion, &1.scope})
    refute {"A1.2", absent} in Enum.map(recorded, &{&1.criterion, &1.scope})
    assert open_findings(org) == []
    assert %{state: :evidenced} = freshness(org, "CC6.6", @day2)
  end

  test "a producer that errors, raises, throws, exits or returns junk records nothing",
       %{org: org} do
    failing = [
      fn -> {:error, :no_report} end,
      fn -> raise "the report is truncated" end,
      fn -> throw(:boom) end,
      fn -> exit(:gone) end,
      fn -> :ok end,
      fn -> {:ok, :not_a_list} end
    ]

    for collect <- failing do
      assert {:error, {:producer_failed, _reason}} =
               Runner.run(ScriptedProducer, org,
                 config: [collect: collect],
                 production_scopes: [@prod],
                 now: @day1
               )
    end

    assert artifacts(org, "CC6.6") == []
    assert findings(org) == []
    assert %{state: :unknown, reason: :no_evidence} = freshness(org, "CC6.6", @day1)
  end

  test "an earlier pass does not survive a producer that cannot read its source", %{org: org} do
    ok = [result(@prod, [check("net-1", :pass, ["CC6.6"])], @day1)]
    assert {:ok, _} = run(org, ok, now: @day1)
    assert %{state: :evidenced} = freshness(org, "CC6.6", @day1)

    assert {:error, {:producer_failed, :no_report}} =
             run(org, [], config: [collect: fn -> {:error, :no_report} end], now: @day2)

    # Nothing new was written; the old artifact ages out on its own.
    assert length(artifacts(org, "CC6.6")) == 1
    later = DateTime.add(@day1, 3 * 86_400, :second)
    assert %{state: :unknown} = freshness(org, "CC6.6", later)
  end

  test "a malformed or duplicated result records nothing", %{org: org} do
    good = result(@prod, [check("net-1", :pass, ["CC6.6"])], @day1)

    malformed = [
      [good, %{scope: @prod, checks: [check("net-1", :fail, ["CC6.6"])], collected_at: @day1}],
      [good, %{scope: "", checks: [], collected_at: @day1}],
      [good, %{scope: @other, checks: :none, collected_at: @day1}],
      [good, %{scope: @other, checks: [], collected_at: "2026-12-03"}],
      [good, result(@other, [%{id: "x", status: :pass}], @day1)],
      [good, result(@other, [check("x", :pass, [:cc66])], @day1)],
      [good, :not_a_map]
    ]

    for results <- malformed do
      assert {:error, {:producer_failed, {:malformed_result, _detail}}} =
               run(org, results, now: @day1)
    end

    assert artifacts(org, "CC6.6") == []
    assert findings(org) == []
  end

  test "a producer that returns nothing keeps every criterion unknown", %{org: org} do
    # No declared production scope: nothing is recorded, nothing is open, and
    # the criterion has no evidence.
    assert {:ok, []} = run(org, [], production_scopes: [], now: @day1)
    assert findings(org) == []
    assert %{state: :unknown, reason: :no_evidence} = freshness(org, "CC6.6", @day1)

    # A declared production scope it owns reported nothing: that is a failure.
    assert {:ok, []} = run(org, [], now: @day1)
    assert length(open_findings(org)) == 2
    assert %{state: :unknown, reason: :open_failure} = freshness(org, "CC6.6", @day1)
  end

  test "rows outside the producer's scope or criteria never count", %{org: org} do
    results = [
      # A scope the producer does not own, even though it is declared production.
      result("repo:example/site", [check("net-1", :fail, ["CC6.6"])], @day1),
      # Checks naming criteria the producer does not declare, or with no verdict.
      result(
        @prod,
        [
          check("acl", :pass, ["CC6.1"]),
          check("net-skip", :skip, ["CC6.6"]),
          check("net-err", :error, ["CC6.6"]),
          check("bk", :manual, ["A1.2"])
        ],
        @day1
      )
    ]

    assert {:ok, recorded} =
             run(org, results, production_scopes: [@prod, "repo:example/site"], now: @day1)

    assert [%{criterion: "CC6.6", scope: "repo:example/site", environment_class: :non_production}] =
             recorded

    assert artifacts(org, "CC6.1") == []
    assert findings(org) == []
    assert %{state: :unknown, reason: :non_production} = freshness(org, "CC6.6", @day1)
    assert %{state: :unknown, reason: :no_evidence} = freshness(org, "A1.2", @day1)
  end

  test "a non-production scope never counts and never opens or resolves a finding",
       %{org: org} do
    failing = [result(@other, [check("net-1", :fail, ["CC6.6"])], @day1)]
    passing = [result(@other, [check("net-1", :pass, ["CC6.6"])], @day1)]

    assert {:ok, [%{environment_class: :non_production}]} =
             run(org, failing, production_scopes: [], now: @day1)

    assert findings(org) == []

    assert {:ok, [%{environment_class: :non_production}]} =
             run(org, passing, production_scopes: [], now: @day1)

    assert %{state: :unknown, reason: :non_production} = freshness(org, "CC6.6", @day1)

    # A production failure is not resolved by a non-production pass.
    prod_fail = [result(@prod, [check("net-1", :fail, ["CC6.6"])], @day1)]
    assert {:ok, _} = run(org, prod_fail, now: @day1)
    assert {:ok, _} = run(org, passing, now: @day2)

    # It stays open (and, since the production scope did not report this time,
    # the run also says so for every declared criterion).
    open = open_findings(org)
    assert Enum.all?(open, &(&1.subject_id == @prod))
    assert "CC6.6" in Enum.map(open, & &1.control_id)
    assert %{state: :unknown, reason: :open_failure} = freshness(org, "CC6.6", @day2)
  end

  test "a failure is filed before its artifact, and a pass resolves only after its artifact",
       %{org: org} do
    future = DateTime.add(@day1, 3_600, :second)

    # The artifact is refused (future-dated); the finding is already open.
    failing = [result(@prod, [check("net-1", :fail, ["CC6.6"])], future)]
    assert {:error, :future_dated} = run(org, failing, now: @day1)
    assert artifacts(org, "CC6.6") == []
    assert [%{control_id: "CC6.6", gap: "evidence_producer_check_failed"}] = open_findings(org)

    # A clean run whose artifact is refused leaves the failure open.
    passing = [
      result(@prod, [check("net-1", :pass, ["CC6.6"])], DateTime.add(@day2, 3_600, :second))
    ]

    assert {:error, :future_dated} = run(org, passing, now: @day2)
    assert [_still_open] = open_findings(org)
    assert %{state: :unknown, reason: :open_failure} = freshness(org, "CC6.6", @day2)
  end

  test "a producer without scope?/2 expects no scope, and counts the declared ones it reports",
       %{org: org} do
    results = [
      result("ci:main", [check("deps", :pass, ["CC7.1"])], @day1),
      result("ci:branch", [check("deps", :pass, ["CC7.1"])], @day1)
    ]

    assert {:ok, recorded} =
             Runner.run(UnscopedProducer, org,
               config: [results: results],
               production_scopes: ["ci:main", "ci:nightly"],
               now: @day1
             )

    assert Enum.sort(Enum.map(recorded, &{&1.scope, &1.environment_class})) ==
             [{"ci:branch", :non_production}, {"ci:main", :production}]

    # "ci:nightly" is declared but this producer claims no scope, so it is not expected.
    assert findings(org) == []
    assert %{state: :evidenced} = freshness(org, "CC7.1", @day1, UnscopedProducer)
  end

  test "a module that is not a producer is refused", %{org: org} do
    assert {:error, {:not_a_producer, Enum}} = Runner.run(Enum, org, [])
    assert {:error, {:not_a_producer, NoSuchModule}} = Runner.run(NoSuchModule, org, [])
  end

  describe "a declared compensation" do
    test "all checks holding and a current review date reads compensated, never met", %{org: org} do
      assert {:ok, [recorded]} = run_compensation(org, compensating_results(), now: @day1)

      assert %{
               criterion: @cc81,
               scope: @github,
               environment_class: :production,
               passed: 3,
               failed: 0,
               compensated: 1
             } = recorded

      assert open_findings(org) == []

      body = artifact_body(org, @cc81)
      assert {body["passed"], body["failed"], body["compensated"]} == {3, 0, 1}

      review = Enum.find(body["checks"], &(&1["id"] == "review_required"))
      assert review["status"] == "compensated"

      assert review["compensation"] == %{
               "checks" => @dependencies,
               "review_by" => "2027-03-04",
               "reason" => "One maintainer"
             }

      result = freshness(org, @cc81, @day1, CompensationProducer)
      assert %{state: :compensated} = result
      refute result.state in [:evidenced, :owned]
    end

    test "each required check failing lapses the compensation" do
      for id <- @dependencies do
        org = Ecto.UUID.generate()

        assert {:ok, [recorded]} =
                 run_compensation(org, compensating_results(%{id => :fail}), now: @day1)

        # The dependency's own failure is recorded too, so two checks failed.
        assert {recorded.failed, recorded.compensated} == {2, 0}
        assert [%{control_id: @cc81, gap: gap}] = open_findings(org)
        assert gap == Runner.check_failed_gap()

        assert %{state: :unknown, reason: :open_failure} =
                 freshness(org, @cc81, @day1, CompensationProducer)
      end
    end

    test "each required check unknown or missing lapses the compensation" do
      for id <- @dependencies, shape <- [:unknown, :missing] do
        org = Ecto.UUID.generate()
        statuses = %{id => if(shape == :unknown, do: :skipped, else: :missing)}

        assert {:ok, [recorded]} =
                 run_compensation(org, compensating_results(statuses), now: @day1)

        assert {recorded.failed, recorded.compensated} == {1, 0}
        assert [%{control_id: @cc81}] = open_findings(org)

        assert %{state: :unknown, reason: :open_failure} =
                 freshness(org, @cc81, @day1, CompensationProducer)
      end
    end

    test "an unknown check never compensates", %{org: org} do
      results = [
        result(
          @github,
          [
            check("status_checks_required", :pass, [@cc81]),
            check("force_push_blocked", :pass, [@cc81]),
            check("deletion_blocked", :skipped, [@cc81]),
            compensated("review_required", [@cc81])
          ],
          @day1
        )
      ]

      assert {:ok, [recorded]} = run_compensation(org, results, now: @day1)
      assert {recorded.failed, recorded.compensated} == {1, 0}
      assert [_open] = open_findings(org)

      assert %{state: :unknown, reason: :open_failure} =
               freshness(org, @cc81, @day1, CompensationProducer)
    end

    test "a review date that has passed lapses the compensation", %{org: org} do
      results = compensating_results(%{}, at: @after_review)

      assert {:ok, [recorded]} = run_compensation(org, results, now: @after_review)

      assert {recorded.failed, recorded.compensated} == {1, 0}
      assert [%{control_id: @cc81, gap: gap}] = open_findings(org)
      assert gap == Runner.check_failed_gap()

      assert %{state: :unknown, reason: :open_failure} =
               freshness(org, @cc81, @after_review, CompensationProducer)
    end

    test "the sweep raises nothing while compensated and raises again after the review date",
         %{org: org} do
      assert {:ok, _} = run_compensation(org, compensating_results(), now: @day1)

      assert {%{state: :compensated}, nil} = sweep_cc81(org, @day1)

      assert {%{state: :unknown, reason: :compensation_expired}, finding} =
               sweep_cc81(org, @after_review, "annual")

      assert finding.status == :unknown
      assert finding.resolved_at == nil
      assert finding.explanation =~ "compensation_expired"
    end

    test "a malformed compensation declaration records nothing", %{org: org} do
      for bad <- [
            %{checks: [], review_by: @review_by},
            %{checks: ["review_required"], review_by: @review_by},
            %{checks: @dependencies, review_by: "2027-03-04"},
            %{checks: @dependencies, review_by: @review_by, reason: 1}
          ] do
        results = compensating_results(%{}, compensation: bad, at: @day1)

        assert {:error, {:producer_failed, {:malformed_result, _}}} =
                 run_compensation(org, results, now: @day1)
      end

      # The runner derives :compensated; a producer that reports it, or pairs a
      # declaration with a pass, is malformed.
      for status <- [:compensated, :pass] do
        results = [
          result(
            @github,
            dependencies(%{}) ++ [compensated("review_required", [@cc81], status: status)],
            @day1
          )
        ]

        assert {:error, {:producer_failed, {:malformed_result, _}}} =
                 run_compensation(org, results, now: @day1)
      end

      assert artifacts(org, @cc81) == []
    end
  end
end
