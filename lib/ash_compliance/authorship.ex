# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.Authorship do
  @moduledoc """
  Who wrote a rule set revision, and that somebody else puts it into force.

  A host that wants the two kept apart names one module, which answers who an actor is:

      config :ash_compliance, authorship: MyApp.ComplianceAuthorship

      defmodule MyApp.ComplianceAuthorship do
        @behaviour AshCompliance.Authorship

        @impl true
        def who(%MyApp.SystemActor{}), do: :system
        def who(%MyApp.User{active: true, id: id}), do: {:person, [id]}
        def who(%MyApp.Agent{acting_for: id}), do: {:automation, [id]}
        def who(_nobody), do: :unknown
      end

  Then `AshCompliance.Resources.RuleSetRevision`

    * records its authors (`author_ids`) when it is drafted, and
    * refuses `activate` to every one of them, whoever calls it, from where, and whatever
      `authorize?:` says. An option that skips policies does not say who is acting.

  With no module configured nothing is recorded and nothing is refused, as before the
  setting existed. A host that turns it on must give its seeds and jobs an actor the module
  answers `:system` for: a call that names no actor is `:unknown`, never the system.

  ## Who the authors are

  No action changes the rules of a revision, so "changed them afterwards" is always another
  revision, and its authors are:

    * everybody behind the actor who drafted it. The answer is a list because someone can
      act as another person, and then both wrote it;
    * the authors of the revision it was made from (`based_on_id`, which the ruleset editor
      fills in);
    * the authors of any revision of the same organization that holds the same rules.

  The last two count only a revision that has never been in force. One that has been was put
  there by somebody who did not write it, so starting from it again makes nobody an author.
  They are recorded when the revision is drafted and never change after that.

  `author_ids` is then

    * `nil` when nobody knows: drafted before the setting, or by an actor that is `:unknown`.
      No person can put it into force. Draft a copy, whose author is whoever copies it;
    * `[]` when the system drafted it and no person did;
    * the people, otherwise.

  ## What it cannot see

  Rules that one person dictates and another types in have one author on record. So does a
  colleague's draft that is retyped with changes and without its `based_on_id`.

  Tailoring (`ProfileRevision`), a policy set's lists and a waiver change what an organization
  decides by too, and are not rule set revisions. This does not cover them.
  """

  alias AshCompliance.Resources.RuleSetRevision

  @typedoc """
  Who an actor is.

    * `{:person, ids}`: a person acting as themselves, or one acting as another, with the
      ids of both;
    * `{:automation, ids}`: a program at work for these people. It writes as them and puts
      nothing into force;
    * `:system`: the host's own machinery, named as such. It may put any revision into force;
    * `:unknown`: anything else, with no actor and an account that is switched off among it.
  """
  @type who :: {:person, [String.t()]} | {:automation, [String.t()]} | :system | :unknown

  @typedoc "Why a revision may not be put into force by an actor."
  @type refusal :: :not_a_person | :author_unknown | :author

  @doc "Who `actor` is. Runs in the action and not in a policy, so it may read."
  @callback who(actor :: term()) :: who()

  @doc "The configured module, or `nil` when nothing is recorded or refused."
  @spec configured() :: module() | nil
  def configured, do: Application.get_env(:ash_compliance, :authorship)

  @doc """
  What the configured module answers for `actor`. An answer outside `t:who/0`, or one that
  names nobody, is `:unknown`. So is every answer when no module is configured.
  """
  @spec who(term()) :: who()
  def who(actor) do
    case configured() do
      nil -> :unknown
      module -> actor |> module.who() |> checked()
    end
  end

  defp checked(:system), do: :system

  defp checked({kind, [_ | _] = ids}) when kind in [:person, :automation] do
    if Enum.all?(ids, &(is_binary(&1) and &1 != "")), do: {kind, ids}, else: :unknown
  end

  defp checked(_other), do: :unknown

  @doc """
  Why `actor` may not put `revision` into force, or `nil` when they may: what
  `activate` answers, for a page that says so before anybody presses the button.

  It reads `author_ids` from the record it is given; `activate` reads the stored one.
  """
  @spec refusal(RuleSetRevision.t() | map(), term()) :: refusal() | nil
  def refusal(revision, actor) do
    if configured(), do: refused(who(actor), Map.get(revision, :author_ids))
  end

  defp refused(:system, _authors), do: nil
  defp refused({:person, _ids}, nil), do: :author_unknown

  defp refused({:person, ids}, authors) when is_list(authors),
    do: if(Enum.any?(ids, &(&1 in authors)), do: :author)

  # An automation, nobody, or a field that was not loaded.
  defp refused({:person, _ids}, _not_loaded), do: :author_unknown
  defp refused(_not_a_person, _authors), do: :not_a_person
end
