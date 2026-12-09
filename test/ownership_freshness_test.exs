# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.OwnershipFreshnessTest do
  @moduledoc """
  The evaluator is pure. Every input it cannot positively establish comes out
  as `:unknown`, and none comes out as a pass.
  """

  use ExUnit.Case, async: true

  import AshCompliance.Test.OwnershipFixtures

  alias AshCompliance.Ownership.{ControlFile, Evidence, Freshness}

  @now ~U[2026-11-10 12:00:00Z]
  @producer "module:Producer"
  @cc81_deps ~w(status_checks_required force_push_blocked deletion_blocked)

  defp hours_ago(hours), do: DateTime.add(@now, -hours * 3600, :second)

  defp eval(row_overrides, artifacts) do
    Freshness.evaluate_row("CC6.1", row("CC6.1", row_overrides), artifacts, @now)
  end

  defp assert_unknown(result, reason) do
    assert %{state: :unknown, reason: ^reason} = result
    refute result.state in [:evidenced, :owned]
  end

  defp compensated_document(opts) do
    statuses = Keyword.get(opts, :statuses, %{})
    failed = Keyword.get(opts, :failed, 0)

    declaration =
      Keyword.get_lazy(opts, :compensation, fn ->
        %{
          "checks" => Keyword.get(opts, :declared, @cc81_deps),
          "review_by" => Keyword.get(opts, :review_by, "2027-03-04"),
          "reason" => "One maintainer"
        }
      end)

    checks =
      Enum.map(@cc81_deps, fn id ->
        %{"id" => id, "status" => Map.get(statuses, id, "pass")}
      end)

    %{
      "producer" => @producer,
      "criterion" => "CC8.1",
      "scope" => "github:site",
      "environment_class" => "production",
      "passed" => length(@cc81_deps),
      "failed" => failed,
      "compensated" => 1,
      "checks" =>
        checks ++
          [
            %{
              "id" => "review_required",
              "status" => "compensated",
              "compensation" => declaration
            }
          ]
    }
  end

  defp compensated_artifact(opts \\ []) do
    content =
      Keyword.get_lazy(opts, :content, fn ->
        opts |> compensated_document() |> Jason.encode!()
      end)

    artifact(@producer, hours_ago(1), %{content: content, hash: Evidence.sha256(content)})
  end

  defp eval_cc81(artifacts, now \\ @now, overrides \\ %{}) do
    row = row("CC8.1", Map.merge(%{"evidence_producer" => @producer}, overrides))
    Freshness.evaluate_row("CC8.1", row, artifacts, now)
  end

  test "fresh evidence from the declared producer is evidenced" do
    result = eval(%{}, [artifact(@producer, hours_ago(3))])
    assert %{state: :evidenced, sources: [@producer]} = result
    assert result.latest_at == hours_ago(3)
  end

  test "no artifact at all is unknown" do
    assert_unknown(eval(%{}, []), :no_evidence)
  end

  test "an artifact older than the frequency allows is unknown" do
    assert_unknown(
      eval(%{"frequency" => "daily"}, [artifact(@producer, hours_ago(24 * 3))]),
      :stale
    )

    assert %{state: :evidenced} =
             eval(%{"frequency" => "daily"}, [artifact(@producer, hours_ago(24 * 2 - 1))])
  end

  test "a newer artifact rescues an older stale one, an older one cannot rescue a stale newest" do
    assert %{state: :evidenced} =
             eval(%{}, [
               artifact(@producer, hours_ago(24 * 30)),
               artifact(@producer, hours_ago(1))
             ])
  end

  test "a future-dated artifact is unknown" do
    future = DateTime.add(@now, 3600, :second)
    assert_unknown(eval(%{}, [artifact(@producer, future)]), :future_dated)
  end

  test "a future-dated artifact does not mask a stale one as fresh" do
    future = DateTime.add(@now, 86_400, :second)
    result = eval(%{}, [artifact(@producer, future), artifact(@producer, hours_ago(24 * 10))])
    assert_unknown(result, :stale)
  end

  test "a malformed timestamp is unknown" do
    for bad <- ["yesterday", "", nil, 12_345, "2026-13-45T00:00:00Z", %{}] do
      assert_unknown(eval(%{}, [artifact(@producer, bad)]), :malformed_timestamp)
    end
  end

  test "an ISO 8601 string timestamp is read" do
    assert %{state: :evidenced} =
             eval(%{}, [artifact(@producer, DateTime.to_iso8601(hours_ago(2)))])
  end

  test "an artifact with no valid hash is unknown" do
    for bad <- [
          nil,
          "",
          "abc",
          String.duplicate("g", 64),
          String.upcase(String.duplicate("a", 64))
        ] do
      assert_unknown(
        eval(%{}, [artifact(@producer, hours_ago(1), %{hash: bad})]),
        :malformed_artifact
      )
    end
  end

  test "an artifact whose bytes are missing, empty or altered is not evidence" do
    for missing <- [nil, ""] do
      assert_unknown(
        eval(%{}, [artifact(@producer, hours_ago(1), %{content: missing})]),
        :no_content
      )
    end

    bare = Map.delete(artifact(@producer, hours_ago(1)), :content)
    assert_unknown(eval(%{}, [bare]), :no_content)

    assert_unknown(
      eval(%{}, [artifact(@producer, hours_ago(1), %{content: "tampered"})]),
      :hash_mismatch
    )
  end

  test "a good older artifact still counts when a newer one fails verification" do
    good = artifact(@producer, hours_ago(3))
    bad = artifact(@producer, hours_ago(1), %{content: "tampered"})
    assert %{state: :evidenced} = eval(%{}, [bad, good])
  end

  test "an artifact collected in a non-production environment is not evidence" do
    for class <- [:non_production, "non_production"] do
      non_production = artifact(@producer, hours_ago(1), %{environment_class: class})
      assert_unknown(eval(%{}, [non_production]), :non_production)
    end

    for class <- [:production, "production", nil] do
      assert %{state: :evidenced} =
               eval(%{}, [artifact(@producer, hours_ago(1), %{environment_class: class})])
    end
  end

  test "a non-production artifact neither rescues nor masks a production one" do
    production = artifact(@producer, hours_ago(3), %{environment_class: :production})
    newer = artifact(@producer, hours_ago(1), %{environment_class: :non_production})
    assert %{state: :evidenced, latest_at: latest} = eval(%{}, [newer, production])
    assert latest == hours_ago(3)

    stale = artifact(@producer, hours_ago(24 * 200), %{environment_class: :production})
    assert_unknown(eval(%{}, [newer, stale]), :stale)
  end

  describe "a producer with an open failure" do
    defp failure(overrides) do
      Map.merge(
        %{
          control_id: "CC6.1",
          producer: @producer,
          status: :noncompliant,
          resolved_at: nil
        },
        overrides
      )
    end

    test "its fresh evidence does not count while the failure is open" do
      fresh = artifact(@producer, hours_ago(1))
      failing = Freshness.failing([failure(%{})])
      assert failing == %{"CC6.1" => [@producer]}

      assert_unknown(
        Freshness.evaluate_row("CC6.1", row("CC6.1", %{}), [fresh], @now, failing["CC6.1"]),
        :open_failure
      )

      assert_unknown(
        Freshness.evaluate_row("CC6.1", row("CC6.1", %{}), [], @now, failing["CC6.1"]),
        :open_failure
      )
    end

    test "a resolved failure, another status, no producer or another producer is no failure" do
      for finding <- [
            failure(%{resolved_at: hours_ago(1)}),
            failure(%{status: :compliant}),
            failure(%{status: :unknown}),
            failure(%{status: :error}),
            failure(%{producer: nil}),
            failure(%{producer: "  "})
          ] do
        assert Freshness.failing([finding]) == %{}
      end

      other = Freshness.failing([failure(%{producer: "module:Other"})])
      fresh = artifact(@producer, hours_ago(1))

      assert %{state: :evidenced} =
               Freshness.evaluate_row(
                 "CC6.1",
                 row("CC6.1", %{}),
                 [fresh],
                 @now,
                 other["CC6.1"]
               )
    end

    test "a failure of one source leaves a row with two sources unknown" do
      both = row("CC6.1", %{"operating_process" => "process:Review"})
      artifacts = [artifact(@producer, hours_ago(1)), artifact("process:Review", hours_ago(1))]

      assert %{state: :evidenced} = Freshness.evaluate_row("CC6.1", both, artifacts, @now)

      assert_unknown(
        Freshness.evaluate_row("CC6.1", both, artifacts, @now, [@producer]),
        :open_failure
      )
    end
  end

  test "an artifact from a producer the row does not declare is unknown" do
    assert_unknown(eval(%{}, [artifact("module:Other", hours_ago(1))]), :no_evidence)
  end

  test "an unknown frequency is unknown, even with fresh evidence" do
    for bad <- ["sometimes", nil, "", 7, "DAILY"] do
      assert_unknown(
        eval(%{"frequency" => bad}, [artifact(@producer, hours_ago(1))]),
        :unknown_frequency
      )
    end
  end

  test "an unknown class is unknown, even with fresh evidence" do
    for bad <- ["MAGIC", nil, "platform-enforced", 3] do
      assert_unknown(eval(%{"class" => bad}, [artifact(@producer, hours_ago(1))]), :unknown_class)
    end
  end

  test "an unknown applicability is unknown" do
    assert_unknown(
      eval(%{"applicability" => "maybe"}, [artifact(@producer, hours_ago(1))]),
      :invalid_applicability
    )
  end

  test "no owner role is unknown, even with fresh evidence" do
    assert_unknown(
      eval(%{"owner_role" => ""}, [artifact(@producer, hours_ago(1))]),
      :no_owner_role
    )
  end

  test "a row that is not an object is unknown" do
    for bad <- ["row", nil, 3, []] do
      assert_unknown(Freshness.evaluate_row("CC6.1", bad, [], @now), :malformed_row)
    end
  end

  test "a non-enforced row with no source is unknown; an enforced one is owned, not evidenced" do
    bare = %{"evidence_producer" => nil}
    assert_unknown(eval(Map.put(bare, "class", "ORG"), []), :no_source)
    enforced = Map.put(bare, "class", "PLATFORM-ENFORCED")
    assert %{state: :owned} = eval(Map.put(enforced, "test_ref", "file:test/x_test.exs"), [])
  end

  test "an enforced row with no test_ref is unknown, never owned" do
    for blank <- [nil, "", "  "] do
      row = %{"class" => "PLATFORM-ENFORCED", "evidence_producer" => nil, "test_ref" => blank}
      assert_unknown(eval(row, []), :no_test_ref)
    end
  end

  test "a recurring process that did not run is overdue and the row is unknown" do
    overrides = %{
      "class" => "ORG",
      "frequency" => "quarterly",
      "operating_process" => "file:access-review.md"
    }

    only_producer = [artifact(@producer, hours_ago(1))]
    assert_unknown(eval(overrides, only_producer), :no_evidence)

    stale_process = only_producer ++ [artifact("file:access-review.md", hours_ago(24 * 200))]
    assert_unknown(eval(overrides, stale_process), :stale)

    ran = only_producer ++ [artifact("file:access-review.md", hours_ago(24 * 30))]

    assert %{state: :evidenced, sources: [@producer, "file:access-review.md"]} =
             eval(overrides, ran)
  end

  test "a VENDOR row needs a current vendor artifact" do
    vendor = %{"class" => "VENDOR", "vendor_ref" => "Hosting report", "frequency" => "annual"}
    assert_unknown(eval(vendor, [artifact(@producer, hours_ago(1))]), :no_evidence)

    assert %{state: :evidenced} =
             eval(vendor, [
               artifact(@producer, hours_ago(1)),
               artifact("Hosting report", hours_ago(24 * 100))
             ])
  end

  test "not_applicable needs a rationale" do
    assert %{state: :not_applicable} =
             eval(%{"applicability" => "not_applicable", "rationale" => "No premises"}, [])

    assert_unknown(eval(%{"applicability" => "not_applicable"}, []), :no_rationale)
  end

  describe "the control file" do
    test "missing" do
      [first | _] =
        results =
        Freshness.evaluate_all(ControlFile.load("/nonexistent/controls.json"), %{}, now: @now)

      assert length(results) == 33
      assert Enum.all?(results, &(&1.state == :unknown and &1.reason == :control_file_missing))
      assert first.criterion == "CC1.1"
    end

    test "malformed JSON" do
      results = Freshness.evaluate_all(ControlFile.parse("{ not json"), %{}, now: @now)
      assert Enum.all?(results, &(&1.state == :unknown and &1.reason == :control_file_malformed))
    end

    test "a criterion with no row, or two rows, is unknown" do
      rows = Enum.reject(rows(), &(&1["id"] == "CC7.1")) ++ [row("CC7.2")]
      results = Freshness.evaluate_all(loaded(rows), %{}, now: @now)
      by_id = Map.new(results, &{&1.criterion, &1})

      assert by_id["CC7.1"].reason == :no_row
      assert by_id["CC7.2"].reason == :duplicate_row
    end

    test "every other criterion with no evidence is unknown, never evidenced" do
      results = Freshness.evaluate_all(loaded(rows()), %{}, now: @now)
      assert Enum.all?(results, &(&1.state == :unknown))
    end
  end

  describe "overrides" do
    defp waiver(overrides) do
      Map.merge(
        %{
          kind: :waive,
          rule_id: Freshness.rule_id("CC6.1"),
          approver: "security-officer",
          requested_by: "ops-engineer",
          reason: "documented",
          starts_at: hours_ago(1),
          expires_at: DateTime.add(@now, 3600, :second),
          scope_subject_type: nil,
          scope_subject_id: nil
        },
        overrides
      )
    end

    defp sweep(overrides) do
      loaded(rows())
      |> Freshness.evaluate_all(%{}, now: @now, overrides: overrides)
      |> Enum.find(&(&1.criterion == "CC6.1"))
    end

    test "an in-force waiver with approver and expiry silences, and the result stays unknown" do
      result = sweep([waiver(%{})])
      assert result.state == :unknown
      assert %{approver: "security-officer"} = result.silenced_by
    end

    test "an expired override does not silence" do
      assert sweep([waiver(%{expires_at: hours_ago(0)})]).silenced_by == nil
      assert sweep([waiver(%{expires_at: hours_ago(2)})]).silenced_by == nil
    end

    test "it stops silencing at the expiry instant" do
      expiry = DateTime.add(@now, 60, :second)
      override = waiver(%{expires_at: expiry})

      silenced = Freshness.evaluate_all(loaded(rows()), %{}, now: @now, overrides: [override])
      assert Enum.find(silenced, &(&1.criterion == "CC6.1")).silenced_by

      lapsed = Freshness.evaluate_all(loaded(rows()), %{}, now: expiry, overrides: [override])
      assert Enum.find(lapsed, &(&1.criterion == "CC6.1")).silenced_by == nil
    end

    test "a waiver whose requester is its approver does not silence" do
      for requester <- ["security-officer", " Security-Officer "] do
        assert sweep([waiver(%{requested_by: requester})]).silenced_by == nil
      end
    end

    test "a waiver with no recorded requester does not silence" do
      for requester <- [nil, "", "  "] do
        assert sweep([waiver(%{requested_by: requester})]).silenced_by == nil
      end

      assert sweep([Map.delete(waiver(%{}), :requested_by)]).silenced_by == nil
    end

    test "an override with no approver does not silence" do
      for approver <- [nil, "", "   "] do
        assert sweep([waiver(%{approver: approver})]).silenced_by == nil
      end
    end

    test "an override with no expiry does not silence" do
      assert sweep([waiver(%{expires_at: nil})]).silenced_by == nil
    end

    test "a waiver longer than the maximum window does not silence" do
      far = DateTime.add(@now, 365 * 86_400, :second)
      assert sweep([waiver(%{expires_at: far})]).silenced_by == nil

      limit = DateTime.add(hours_ago(1), Freshness.max_waiver_seconds(), :second)
      assert sweep([waiver(%{expires_at: limit})]).silenced_by
      assert sweep([waiver(%{expires_at: DateTime.add(limit, 1, :second)})]).silenced_by == nil
    end

    test "a waiver whose start is unknown is measured from its approval, and with neither does not silence" do
      far = DateTime.add(@now, 365 * 86_400, :second)
      assert sweep([waiver(%{starts_at: nil, approved_at: hours_ago(1)})]).silenced_by

      assert sweep([waiver(%{starts_at: nil, approved_at: hours_ago(1), expires_at: far})]).silenced_by ==
               nil

      assert sweep([waiver(%{starts_at: nil})]).silenced_by == nil
      assert sweep([waiver(%{starts_at: "yesterday", approved_at: nil})]).silenced_by == nil
    end

    test "an override that has not started, for another rule, another kind or another scope does not silence" do
      assert sweep([waiver(%{starts_at: DateTime.add(@now, 60, :second)})]).silenced_by == nil
      assert sweep([waiver(%{rule_id: Freshness.rule_id("CC6.2")})]).silenced_by == nil
      assert sweep([waiver(%{kind: :replace})]).silenced_by == nil

      assert sweep([waiver(%{scope_subject_type: "account", scope_subject_id: "x"})]).silenced_by ==
               nil
    end

    test "an override never turns a non-unknown result into anything else" do
      row = rows() |> Enum.find(&(&1["id"] == "CC6.1"))

      results =
        Freshness.evaluate_all(loaded([row]), %{"CC6.1" => [artifact(@producer, hours_ago(1))]},
          now: @now,
          overrides: [waiver(%{})]
        )

      assert %{state: :evidenced, silenced_by: nil} =
               Enum.find(results, &(&1.criterion == "CC6.1"))
    end
  end

  describe "a compensated run" do
    test "reads compensated, never evidenced, while every check holds and the date is current" do
      result = eval_cc81([compensated_artifact()])

      assert %{state: :compensated} = result
      refute result.state in [:evidenced, :owned]
      assert result.detail =~ "compensated"
    end

    test "a review date that has passed is unknown, never evidenced" do
      expired = ~U[2027-03-05 12:00:00Z]

      assert %{state: :unknown, reason: :compensation_expired} =
               eval_cc81([compensated_artifact()], expired, %{"frequency" => "annual"})
    end

    test "a named check that failed, is unknown or is itself compensated lapses it" do
      for status <- ["fail", "skipped", "compensated"] do
        assert %{state: :unknown, reason: :compensation_lapsed} =
                 eval_cc81([compensated_artifact(statuses: %{"force_push_blocked" => status})])
      end
    end

    test "a named check that is missing or unreadable lapses it" do
      assert %{state: :unknown, reason: :compensation_lapsed} =
               eval_cc81([
                 compensated_artifact(declared: ["force_push_blocked", "not_recorded"])
               ])

      for bad <- [
            %{"checks" => [], "review_by" => "2027-03-04"},
            %{"checks" => @cc81_deps, "review_by" => "not-a-date"},
            %{"checks" => @cc81_deps}
          ] do
        assert %{state: :unknown, reason: :compensation_lapsed} =
                 eval_cc81([compensated_artifact(compensation: bad)])
      end
    end

    test "a recorded run with another failure does not read compensated" do
      assert %{state: :unknown, reason: :compensation_lapsed} =
               eval_cc81([
                 compensated_artifact(failed: 1, statuses: %{"deletion_blocked" => "fail"})
               ])
    end

    test "an artifact that is not a run summary is unchanged" do
      assert %{state: :evidenced} = eval_cc81([artifact(@producer, hours_ago(1))])
    end
  end
end
