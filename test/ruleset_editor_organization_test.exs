# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.RulesetEditorOrganizationTest do
  @moduledoc """
  The editor works on one organization: the one the host names, or the one in the route's
  path when the host names none. Nothing a client sends moves it to another, or brings
  another's revision into it.

  Run with no scope, with an `AshCompliance.ReadScope` and with an `AshCompliance.WriteScope`
  beside it, because a host need not have either.
  """

  use AshCompliance.WebConnCase, async: false

  alias AshCompliance.Domain
  alias AshCompliance.Test.Support
  alias AshCompliance.Web.TestOrg

  @org TestOrg.organization_id()

  defmodule Scope do
    @moduledoc false
    @behaviour AshCompliance.ReadScope

    @impl true
    def organization(_actor), do: {:ok, TestOrg.organization_id()}
  end

  defmodule Prefixed do
    @moduledoc false
    def script_name, do: ["app"]
  end

  setup do
    other = Ecto.UUID.generate()
    %{other: other, theirs: revision(other), mine: revision(@org)}
  end

  defp revision(organization_id) do
    Support.rule_set_revision(
      organization_id: organization_id,
      name: "rules-" <> Support.unique()
    )
  end

  defp reload(revision), do: Domain.get_rule_set_revision_by_id!(revision.id, authorize?: false)

  defp drafts(organization_id),
    do: Domain.rule_set_revisions_for_organization!(organization_id, authorize?: false)

  defp bundle(organization_id),
    do: Domain.latest_policy_bundle!(organization_id, authorize?: false)

  defp organization?(view, id),
    do: has_element?(view, "#ruleset-editor-live[data-organization-id='#{id}']")

  defp open?(view, revision),
    do: has_element?(view, "#rule-set-editor[data-revision-id='#{revision.id}']")

  # What a client can send that names a revision, then every step of the lifecycle.
  defp press_everything(view, revision) do
    state = %{
      "revision_id" => revision.id,
      "organization_id" => revision.organization_id,
      "name" => revision.name,
      "revision" => revision.revision,
      "layer" => "tenant_supplement"
    }

    ids = %{
      "id" => revision.id,
      "revision_id" => revision.id,
      "organization_id" => revision.organization_id
    }

    for event <- ["select", "validate", "approve", "activate"],
        do: render_submit(view, event, ids)

    render_submit(view, "draft", Map.put(ids, "state", Jason.encode!(state)))

    for event <- ["validate", "approve", "activate"], do: render_submit(view, event, ids)
    render_submit(view, "compile_bundle", Map.put(ids, "label", "pressed"))
    render_submit(view, "activate_bundle", ids)
  end

  defp scope(keys) do
    for key <- keys do
      Application.put_env(:ash_compliance, key, Scope)
      on_exit(fn -> Application.delete_env(:ash_compliance, key) end)
    end

    :ok
  end

  for keys <- [[], [:read_scope], [:read_scope, :write_scope]] do
    describe "with #{inspect(keys)} set" do
      setup do: scope(unquote(keys))

      test "no parameter overrides the host's organization", %{conn: conn, other: other} do
        for path <- [
              "/editor?org=#{other}",
              "/editor?organization_id=#{other}",
              "/orgs/#{other}/editor",
              "/orgs/#{other}/editor?org=#{other}&organization_id=#{other}"
            ] do
          {:ok, view, _html} = live(conn, path)
          assert organization?(view, @org), path
        end
      end

      test "everything the editor writes is the host's organization's", ctx do
        {:ok, view, _html} = live(ctx.conn, "/editor?org=#{ctx.other}")
        press_everything(view, ctx.theirs)

        assert reload(ctx.theirs).status == :draft
        assert [%{id: id}] = drafts(ctx.other)
        assert id == ctx.theirs.id
        assert bundle(ctx.other) == nil

        # The editor did work: the draft it was sent is this organization's, and live.
        assert [%{status: :active}] = Enum.reject(drafts(@org), &(&1.id == ctx.mine.id))
        assert %{status: :active, label: "pressed"} = bundle(@org)
      end

      test "another organization's revision does not open", ctx do
        for path <- ["/editor?revision=#{ctx.theirs.id}", "/rule-sets/#{ctx.theirs.id}/editor"] do
          {:ok, view, html} = live(ctx.conn, path)
          refute open?(view, ctx.theirs)
          refute html =~ ctx.theirs.name
        end

        {:ok, view, _html} = live(ctx.conn, "/editor?revision=#{ctx.mine.id}")
        assert open?(view, ctx.mine)

        refute render_click(view, "select", %{"id" => ctx.theirs.id}) =~ ctx.theirs.name
        refute open?(view, ctx.theirs)
      end
    end
  end

  test "a shared revision does not open: its lifecycle is every organization's", %{conn: conn} do
    shared = revision(nil)
    {:ok, view, _html} = live(conn, "/editor?revision=#{shared.id}")
    refute open?(view, shared)

    render_click(view, "select", %{"id" => shared.id})
    for event <- ["validate", "approve", "activate"], do: render_submit(view, event, %{})
    assert reload(shared).status == :draft
  end

  test "a revision id that is not one id opens nothing", ctx do
    for query <- ["revision=nonsense", "revision[]=#{ctx.mine.id}", "revision[is_nil]=false"] do
      {:ok, view, _html} = live(ctx.conn, "/editor?#{query}")
      refute has_element?(view, "#rule-set-editor[data-revision-id]"), query
    end
  end

  test "under both scopes, the path of another organization writes nothing there", ctx do
    scope([:read_scope, :write_scope])
    {:ok, view, _html} = live(ctx.conn, "/routed/#{ctx.other}/editor?revision=#{ctx.theirs.id}")
    refute open?(view, ctx.theirs)
    press_everything(view, ctx.theirs)

    assert reload(ctx.theirs).status == :draft
    assert [_only_theirs] = drafts(ctx.other)
    assert bundle(ctx.other) == nil
    assert length(drafts(@org)) == 1
  end

  describe "a host that names no organization" do
    test "takes it from the route's path", %{conn: conn, other: other, theirs: theirs} do
      {:ok, view, _html} = live(conn, "/routed/#{other}/editor?revision=#{theirs.id}")
      assert organization?(view, other)
      assert open?(view, theirs)

      render_submit(view, "compile_bundle", %{})
      assert %{status: :compiled} = bundle(other)
    end

    test "reads the path's id in any case, as one organization", ctx do
      path = "/routed/#{String.upcase(ctx.other)}/editor?revision=#{ctx.theirs.id}"
      {:ok, view, _html} = live(ctx.conn, path)
      assert open?(view, ctx.theirs)
    end

    test "ignores the query string beside the path", %{conn: conn, other: other} do
      query = "org=#{@org}&organization_id=#{@org}"
      {:ok, view, _html} = live(conn, "/routed/#{other}/editor?#{query}")
      assert organization?(view, other)
    end

    test "has none when only the query string names one", %{conn: conn, other: other} do
      for query <- ["", "?org=#{other}", "?organization_id=#{other}"] do
        assert_raise RuntimeError, ~r/has no organization/, fn ->
          live(conn, "/routed/editor#{query}")
        end
      end
    end

    test "opens no revision of an organization other than the path's", ctx do
      {:ok, view, _html} = live(ctx.conn, "/routed/#{ctx.other}/editor?revision=#{ctx.mine.id}")
      refute open?(view, ctx.mine)
      press_everything(view, ctx.mine)
      assert reload(ctx.mine).status == :draft
      assert bundle(@org) == nil
    end
  end

  test "moving to another organization's route leaves the first one's work behind", ctx do
    {:ok, view, _html} = live(ctx.conn, "/routed/#{@org}/editor?revision=#{ctx.mine.id}")
    render_submit(view, "compile_bundle", %{})
    assert %{status: :compiled} = bundle(@org)

    html = render_patch(view, "/routed/#{ctx.other}/editor?revision=#{ctx.mine.id}")
    assert organization?(view, ctx.other)
    refute html =~ ctx.mine.name

    for event <- ["validate", "activate_bundle"], do: render_submit(view, event, %{})
    assert reload(ctx.mine).status == :draft
    assert %{status: :compiled} = bundle(@org)
  end

  test "the path is read behind an endpoint's script name", %{other: other} do
    socket =
      AshCompliance.Web.RulesetEditorLive.Impl.mount(%Phoenix.LiveView.Socket{
        endpoint: Prefixed,
        router: AshCompliance.Web.TestRouter
      })

    uri = "http://www.example.com/app/routed/#{other}/editor?organization_id=#{@org}"

    socket =
      AshCompliance.Web.RulesetEditorLive.Impl.handle_params(
        %{},
        uri,
        socket,
        Domain,
        :error,
        nil,
        nil
      )

    assert socket.assigns.organization_id == other
  end

  test "a host whose source has no answer gets no organization from the URL", ctx do
    for path <- ["/unresolved/#{ctx.other}/editor", "/unresolved/#{ctx.other}/editor?org=#{@org}"] do
      assert_raise RuntimeError, ~r/has no organization/, fn -> live(ctx.conn, path) end
    end
  end
end
