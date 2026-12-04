# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.Evidence.Failure do
  @moduledoc """
  Opens and resolves the finding an evidence producer files when its own check
  fails.

  A producer that records evidence must also say when what it checked failed,
  or an earlier pass would keep the criterion evidenced. It does that with a
  `:noncompliant` finding naming itself as the finding's `producer`: while that
  finding is open (no `resolved_at`), the freshness evaluator counts none of the
  producer's evidence for the criterion (`AshCompliance.Ownership.Freshness`).
  A later clean run resolves it.

  `AshCompliance.Evidence.Runner` uses this for every `AshCompliance.Evidence.Producer`.
  A producer that does not fit the runner's shape (a test run reported once, an
  integrity check run by a job) calls `open/2` and `resolve/2` itself.

  The finding is written at its grain, `%{organization_id, control_id,
  subject_type, subject_id}`, through the projection resource's own write
  surface (`upsert_finding_grain`, `apply_finding_ops`), as the freshness sweep
  files its findings. Both functions take `:actor` and `:authorize?`; the
  default is `authorize?: false`, because this is trusted machinery acting on a
  check's own verdict. A host that calls it on a person's behalf passes the
  actor and `authorize?: true`.
  """

  alias AshCompliance.Domain

  @typedoc "Where a finding is filed: one subject against one control in one organization."
  @type grain :: %{
          required(:organization_id) => String.t(),
          required(:control_id) => String.t(),
          required(:subject_type) => String.t(),
          required(:subject_id) => String.t()
        }

  @max_explanation 1_000

  @doc """
  Opens (or keeps open) the finding at `grain` for a failed check.

  Sets status `:noncompliant`, the severity, the gap, the producer,
  `last_seen_at` and the explanation, clears `resolved_at`, and sets
  `first_seen_at` only when the finding has none, so a failure that persists
  across runs keeps the time it was first seen.

  Required options: `:producer` (the collector name the producer's artifacts
  carry), `:gap` (a short code for what failed), `:explanation`. Optional:
  `:now` (default now), `:severity` (default `:high`), `:actor`, `:authorize?`
  (default `false`).

  Returns `{:ok, finding}`, or `{:error, reason}` for a malformed grain, a blank
  producer or gap, or a failed write.
  """
  @spec open(grain(), keyword()) :: {:ok, struct()} | {:error, term()}
  def open(grain, opts) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)

    with {:ok, grain} <- check_grain(grain),
         {:ok, producer} <- required(opts, :producer),
         {:ok, gap} <- required(opts, :gap),
         {:ok, row} <- Domain.upsert_finding_grain(grain, ash_opts(opts)) do
      first_seen = if row.first_seen_at, do: [], else: [{:set, :first_seen_at, now}]

      ops =
        first_seen ++
          [
            {:set, :status, :noncompliant},
            {:set, :severity, Keyword.get(opts, :severity, :high)},
            {:set, :gap, gap},
            {:set, :producer, producer},
            {:set, :last_seen_at, now},
            {:set, :resolved_at, nil},
            {:set, :explanation, explanation(opts)}
          ]

      Domain.apply_finding_ops(row, ops, ash_opts(opts))
    end
  end

  @doc """
  Resolves the open finding at `grain`, if there is one.

  Sets `resolved_at` and `last_seen_at` to `:now` and replaces the
  explanation. The status is left as it was: `resolved_at` says when the check
  passed again.

  Options: `:now`, `:explanation` (default `"The check passed again."`),
  `:producer` (resolve only a finding that names this producer), `:gaps`
  (resolve only a finding whose gap is in this list), `:actor`, `:authorize?`
  (default `false`).

  Returns `{:ok, finding}` for the finding it resolved, `{:ok, nil}` when
  nothing open at the grain matched, or `{:error, reason}`.
  """
  @spec resolve(grain(), keyword()) :: {:ok, struct() | nil} | {:error, term()}
  def resolve(grain, opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)

    with {:ok, grain} <- check_grain(grain),
         {:ok, finding} <-
           Domain.finding_at_grain(
             grain.organization_id,
             grain.control_id,
             grain.subject_type,
             grain.subject_id,
             ash_opts(opts)
           ) do
      if open?(finding, opts) do
        Domain.apply_finding_ops(
          finding,
          [
            {:set, :resolved_at, now},
            {:set, :last_seen_at, now},
            {:set, :explanation,
             String.slice(
               Keyword.get(opts, :explanation, "The check passed again."),
               0,
               @max_explanation
             )}
          ],
          ash_opts(opts)
        )
      else
        {:ok, nil}
      end
    end
  end

  defp open?(nil, _opts), do: false

  defp open?(finding, opts) do
    is_nil(finding.resolved_at) and
      matches?(Keyword.fetch(opts, :producer), &(&1 == finding.producer)) and
      matches?(Keyword.fetch(opts, :gaps), &(finding.gap in &1))
  end

  defp matches?(:error, _fun), do: true
  defp matches?({:ok, value}, fun), do: fun.(value)

  defp explanation(opts) do
    opts |> Keyword.get(:explanation, "") |> to_string() |> String.slice(0, @max_explanation)
  end

  defp ash_opts(opts),
    do: [actor: opts[:actor], authorize?: Keyword.get(opts, :authorize?, false)]

  defp required(opts, key) do
    case Keyword.get(opts, key) do
      value when is_binary(value) ->
        if String.trim(value) == "", do: {:error, {:missing, key}}, else: {:ok, value}

      _other ->
        {:error, {:missing, key}}
    end
  end

  @grain_fields [:organization_id, :control_id, :subject_type, :subject_id]

  defp check_grain(grain) when is_map(grain) do
    Enum.reduce_while(@grain_fields, {:ok, %{}}, fn field, {:ok, acc} ->
      case grain_field(field, Map.get(grain, field)) do
        {:ok, value} -> {:cont, {:ok, Map.put(acc, field, value)}}
        :error -> {:halt, {:error, {:invalid_grain, field}}}
      end
    end)
  end

  defp check_grain(_grain), do: {:error, {:invalid_grain, :not_a_map}}

  defp grain_field(:organization_id, value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> :error
    end
  end

  defp grain_field(_field, value) when is_binary(value) do
    if String.trim(value) == "", do: :error, else: {:ok, value}
  end

  defp grain_field(_field, _value), do: :error
end
