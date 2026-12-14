# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.Authorship.Refused do
  @moduledoc """
  A rule set revision that this actor may not put into force (`AshCompliance.Authorship`).

  `reason` is one of `t:AshCompliance.Authorship.refusal/0`. The message is about the person
  asking and never names another author.
  """

  use Splode.Error, fields: [:reason], class: :forbidden

  @impl true
  def message(%{reason: :author}),
    do: "you wrote these rules or worked on them, so somebody else must put them into force"

  def message(%{reason: :author_unknown}),
    do:
      "who wrote this draft is not on record: copy it to a new draft, and have somebody else put that one into force"

  def message(%{reason: :not_a_person}),
    do: "only a person with an active account, acting for themselves, puts a rule set into force"
end
