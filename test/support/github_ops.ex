defmodule AshCompliance.Test.GithubOps do
  @moduledoc """
  A scripted stand-in for the host's declared GitHub operations. Each of the
  five reads answers from the route table a test installs
  (`Application.put_env(:ash_compliance_test, :github_routes, %{})`), in the
  contract `AshCompliance.Evidence.Producers.GithubBranchProtection` stands in
  for: `{:ok, body} | {:error, AshOperations.Error.t()}`. Nothing reaches the
  network or a transport.
  """

  alias AshOperations.Error

  def get_repository(%{owner: owner, repo: repo}, _opts),
    do: route("/repos/#{owner}/#{repo}")

  def list_branch_rules(%{owner: owner, repo: repo, branch: branch}, _opts),
    do: route("/repos/#{owner}/#{repo}/rules/branches/#{branch}")

  def get_repository_ruleset(%{owner: owner, repo: repo, ruleset_id: id}, _opts),
    do: route("/repos/#{owner}/#{repo}/rulesets/#{id}")

  def get_organization_ruleset(%{org: org, ruleset_id: id}, _opts),
    do: route("/orgs/#{org}/rulesets/#{id}")

  def get_branch_protection(%{owner: owner, repo: repo, branch: branch}, _opts),
    do: route("/repos/#{owner}/#{repo}/branches/#{branch}/protection")

  defp route(path) do
    table = Application.get_env(:ash_compliance_test, :github_routes, %{})

    case Map.get(table, path, {:error, %{reason: :forbidden}}) do
      {:ok, body} ->
        send(self(), {:github, path})
        {:ok, body}

      {:error, attrs} when is_map(attrs) ->
        send(self(), {:github, path})
        {:error, struct(Error, attrs)}
    end
  end
end
