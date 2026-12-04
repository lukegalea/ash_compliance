# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.OscalMappingTest do
  @moduledoc """
  `AshCompliance.Oscal.Mapping`: an OSCAL 1.2.3 mapping collection read as data. The
  example documents pass NIST's official mapping schema (vendored in `priv/oscal/1.2.3/`,
  pinned below); lookups follow maps in both directions and never return
  `no-relationship`; a document missing a part the lookups need is refused; and the hash
  is the content's, whatever order its keys arrive in.
  """

  use ExUnit.Case, async: true

  alias AshCompliance.Oscal.Mapping

  @schema_path "priv/oscal/1.2.3/oscal_mapping_schema.json"
  @schema_sha256 "ed28b68c8e56cc7d39f0c6076a5d7da3e8100fbe25abf5bb731120bd34f8817e"

  defp item(id), do: %{"type" => "control", "id-ref" => id}

  defp map_entry(uuid, relationship, sources, targets) do
    %{
      "uuid" => uuid,
      "relationship" => relationship,
      "sources" => Enum.map(sources, &item/1),
      "targets" => Enum.map(targets, &item/1)
    }
  end

  # Two frameworks with made-up control ids: SRC is the one asked about, TGT the one
  # evidenced.
  defp document(maps \\ nil) do
    %{
      "mapping-collection" => %{
        "uuid" => "5f0a3c34-8f3e-4b8e-9a0c-6d1c2b3a4f51",
        "metadata" => %{
          "title" => "SRC to TGT",
          "last-modified" => "2026-12-04T00:00:00Z",
          "version" => "1.0.0",
          "oscal-version" => "1.2.3"
        },
        "provenance" => %{
          "method" => "human",
          "matching-rationale" => "semantic",
          "status" => "complete",
          "mapping-description" => "Example mapping between two made-up frameworks."
        },
        "mappings" => [
          %{
            "uuid" => "0b6f8a4e-2d1c-4e5f-8a9b-1c2d3e4f5a6b",
            "source-resource" => %{"type" => "catalog", "href" => "https://example.org/src.json"},
            "target-resource" => %{"type" => "catalog", "href" => "https://example.org/tgt.json"},
            "maps" =>
              maps ||
                [
                  map_entry(
                    "8c1d2e3f-4a5b-4c6d-8e7f-9a0b1c2d3e4f",
                    "intersects-with",
                    ["SRC-1"],
                    ["TGT-1", "TGT-2"]
                  ),
                  map_entry("9d2e3f4a-5b6c-4d7e-8f9a-0b1c2d3e4f5a", "subset-of", ["SRC-2"], [
                    "TGT-1"
                  ]),
                  map_entry(
                    "ae3f4a5b-6c7d-4e8f-9a0b-1c2d3e4f5a6b",
                    "no-relationship",
                    ["SRC-3"],
                    ["TGT-3"]
                  )
                ]
          }
        ]
      }
    }
  end

  test "the vendored schema is NIST's v1.2.3 release asset, unchanged" do
    hash = :sha256 |> :crypto.hash(File.read!(@schema_path)) |> Base.encode16(case: :lower)
    assert hash == @schema_sha256
  end

  test "the example document passes NIST's mapping schema" do
    assert Mapping.validate(document()) == :ok
  end

  test "a document that breaks the schema fails validation" do
    broken = update_in(document(), ["mapping-collection"], &Map.delete(&1, "provenance"))
    assert {:error, %{valid: false}} = Mapping.validate(broken)
  end

  test "parse reads the collection's identity and its maps" do
    assert {:ok, %Mapping{} = mapping} = Mapping.parse(document())

    assert mapping.uuid == "5f0a3c34-8f3e-4b8e-9a0c-6d1c2b3a4f51"
    assert mapping.title == "SRC to TGT"
    assert mapping.version == "1.0.0"
    assert [%{source: %{type: "catalog"}, maps: maps}] = mapping.mappings
    assert length(maps) == 3
  end

  test "parse takes JSON text too" do
    assert {:ok, %Mapping{version: "1.0.0"}} = Mapping.parse(Jason.encode!(document()))
  end

  test "targets follows maps from a source control, with the stated relationship" do
    {:ok, mapping} = Mapping.parse(document())

    assert [
             %{id: "TGT-1", type: "control", relationship: "intersects-with"} = first,
             %{id: "TGT-2", relationship: "intersects-with"}
           ] = Mapping.targets(mapping, "SRC-1")

    assert first.mapping == "0b6f8a4e-2d1c-4e5f-8a9b-1c2d3e4f5a6b"
    assert first.map == "8c1d2e3f-4a5b-4c6d-8e7f-9a0b1c2d3e4f"
    assert Mapping.targets(mapping, "SRC-404") == []
  end

  test "sources reads the maps the other way, keeping the source-to-target relationship" do
    {:ok, mapping} = Mapping.parse(document())

    assert [
             %{id: "SRC-1", relationship: "intersects-with"},
             %{id: "SRC-2", relationship: "subset-of"}
           ] = Mapping.sources(mapping, "TGT-1")
  end

  test "a no-relationship map is kept but never returned by a lookup" do
    {:ok, mapping} = Mapping.parse(document())

    assert Enum.any?(hd(mapping.mappings).maps, &(&1.relationship == "no-relationship"))
    assert Mapping.targets(mapping, "SRC-3") == []
    assert Mapping.sources(mapping, "TGT-3") == []
  end

  test "an unknown relationship in the OSCAL namespace is refused" do
    doc = document([map_entry("bf4a5b6c-7d8e-4f9a-8b1c-2d3e4f5a6b7c", "close-to", ["A"], ["B"])])

    assert {:error, message} = Mapping.parse(doc)
    assert message =~ "mappings[0].maps[0].relationship"
    assert message =~ "close-to"
  end

  test "a map in its own namespace may use its own relationship" do
    entry =
      "bf4a5b6c-7d8e-4f9a-8b1c-2d3e4f5a6b7c"
      |> map_entry("close-to", ["A"], ["B"])
      |> Map.put("ns", "https://example.org/ns")

    assert {:ok, mapping} = Mapping.parse(document([entry]))
    assert [%{id: "B", relationship: "close-to"}] = Mapping.targets(mapping, "A")
  end

  test "a document missing a part the lookups need is refused, naming where" do
    no_targets =
      document([%{"uuid" => "u", "relationship" => "equal-to", "sources" => [item("A")]}])

    assert {:error, "mappings[0].maps[0].targets: missing or empty"} = Mapping.parse(no_targets)

    no_version =
      update_in(document(), ["mapping-collection", "metadata"], &Map.delete(&1, "version"))

    assert {:error, "metadata: \"version\" is missing or not a string"} =
             Mapping.parse(no_version)

    assert {:error, _} = Mapping.parse(%{"catalog" => %{}})
    assert {:error, "not valid JSON: " <> _} = Mapping.parse("{")
  end

  test "the hash is the content's: key order does not change it, content does" do
    {:ok, a} = Mapping.parse(document())
    {:ok, b} = document() |> Jason.encode!() |> Jason.decode!() |> Mapping.parse()

    reordered =
      update_in(document(), ["mapping-collection"], fn collection ->
        collection |> Enum.reverse() |> Map.new()
      end)

    {:ok, c} = Mapping.parse(reordered)

    changed =
      put_in(document(), ["mapping-collection", "metadata", "version"], "1.0.1")

    {:ok, d} = Mapping.parse(changed)

    assert a.sha256 =~ ~r/\A[0-9a-f]{64}\z/
    assert a.sha256 == b.sha256
    assert a.sha256 == c.sha256
    refute a.sha256 == d.sha256
  end

  describe "diff/2" do
    @mapping_uuid "0b6f8a4e-2d1c-4e5f-8a9b-1c2d3e4f5a6b"

    defp pair(source, target),
      do: %{
        mapping: @mapping_uuid,
        source: %{type: "control", id: source},
        target: %{type: "control", id: target}
      }

    defp update_maps(doc, fun),
      do: update_in(doc, ["mapping-collection", "mappings", Access.at(0), "maps"], fun)

    defp update_map(doc, index, fun), do: update_maps(doc, &List.update_at(&1, index, fun))

    test "a collection compared with itself has no changes, as a map or as JSON" do
      assert Mapping.diff(document(), document()) == {:ok, []}
      assert Mapping.diff(Jason.encode!(document()), document()) == {:ok, []}
    end

    test "reordering maps, mappings and keys is not a change" do
      reordered =
        document()
        |> update_maps(&Enum.reverse/1)
        |> update_in(["mapping-collection"], &(&1 |> Enum.reverse() |> Map.new()))

      assert Mapping.diff(document(), reordered) == {:ok, []}
    end

    test "a pair moving to another map with the same statement is not a change" do
      # SRC-1 -> TGT-2 leaves its two-target map for a map of its own, same relationship.
      split =
        document()
        |> update_map(0, &Map.put(&1, "targets", [item("TGT-1")]))
        |> update_maps(
          &(&1 ++
              [
                map_entry(
                  "cf5b6c7d-8e9f-4a0b-9c1d-2e3f4a5b6c7d",
                  "intersects-with",
                  ["SRC-1"],
                  ["TGT-2"]
                )
              ])
        )

      assert Mapping.diff(document(), split) == {:ok, []}
    end

    test "a relationship change is reported once, for each pair its map relates" do
      new = update_map(document(), 1, &Map.put(&1, "relationship", "equal-to"))

      assert Mapping.diff(document(), new) ==
               {:ok,
                [
                  %{
                    aspect: :pairs,
                    kind: :changed,
                    subject: pair("SRC-2", "TGT-1"),
                    option: "relationship",
                    from: "subset-of",
                    to: "equal-to"
                  }
                ]}

      # One map relating SRC-1 to two targets is two pairs, each changed once.
      new = update_map(document(), 0, &Map.put(&1, "relationship", "superset-of"))
      {:ok, changes} = Mapping.diff(document(), new)

      assert Enum.map(changes, &{&1.subject, &1.option, &1.from, &1.to}) == [
               {pair("SRC-1", "TGT-1"), "relationship", "intersects-with", "superset-of"},
               {pair("SRC-1", "TGT-2"), "relationship", "intersects-with", "superset-of"}
             ]
    end

    test "a change to or from no-relationship is reported" do
      new = update_map(document(), 2, &Map.put(&1, "relationship", "equal-to"))

      assert {:ok, [%{subject: subject, from: "no-relationship", to: "equal-to"}]} =
               Mapping.diff(document(), new)

      assert subject == pair("SRC-3", "TGT-3")
    end

    test "added and removed pairs are each reported once, with their statement" do
      new =
        document()
        |> update_maps(&List.delete_at(&1, 1))
        |> update_maps(
          &(&1 ++
              [
                map_entry("df6c7d8e-9f0a-4b1c-8d2e-3f4a5b6c7d8e", "equal-to", ["SRC-4"], ["TGT-4"])
              ])
        )

      assert Mapping.diff(document(), new) ==
               {:ok,
                [
                  %{
                    aspect: :pairs,
                    kind: :removed,
                    subject: pair("SRC-2", "TGT-1"),
                    option: nil,
                    from: %{"relationship" => "subset-of"},
                    to: nil
                  },
                  %{
                    aspect: :pairs,
                    kind: :added,
                    subject: pair("SRC-4", "TGT-4"),
                    option: nil,
                    from: nil,
                    to: %{"relationship" => "equal-to"}
                  }
                ]}

      {:ok, back} = Mapping.diff(new, document())

      assert Enum.map(back, &{&1.kind, &1.subject}) == [
               {:added, pair("SRC-2", "TGT-1")},
               {:removed, pair("SRC-4", "TGT-4")}
             ]
    end

    test "a source item that becomes a statement is a different pair" do
      new =
        update_map(document(), 1, fn entry ->
          Map.put(entry, "sources", [%{"type" => "statement", "id-ref" => "SRC-2"}])
        end)

      assert {:ok, [%{kind: :removed, subject: removed}, %{kind: :added, subject: added}]} =
               Mapping.diff(document(), new)

      assert removed == pair("SRC-2", "TGT-1")
      assert added.source == %{type: "statement", id: "SRC-2"}
    end

    test "remarks and properties of a map and of its items are compared" do
      remarked =
        document()
        |> update_map(1, &Map.put(&1, "remarks", "Reviewed."))
        |> update_map(1, fn entry ->
          prop = %{"name" => "reviewer", "value" => "alice"}
          Map.update!(entry, "targets", fn [t] -> [Map.put(t, "props", [prop])] end)
        end)

      assert {:ok, [remarks, target]} = Mapping.diff(document(), remarked)

      assert %{subject: subject, option: "remarks", from: nil, to: "Reviewed."} = remarks
      assert subject == pair("SRC-2", "TGT-1")

      assert %{option: "target", from: nil, to: %{"props" => [%{"name" => "reviewer"}]}} =
               target

      # The map's uuid is not part of what it says.
      renamed =
        update_map(document(), 1, &Map.put(&1, "uuid", "ef7d8e9f-0a1b-4c2d-9e3f-4a5b6c7d8e9f"))

      assert Mapping.diff(document(), renamed) == {:ok, []}
    end

    test "a mapping pointing at another version of a catalog is reported" do
      new =
        put_in(
          document(),
          ["mapping-collection", "mappings", Access.at(0), "target-resource", "href"],
          "https://example.org/tgt-v2.json"
        )

      assert {:ok, [change]} = Mapping.diff(document(), new)

      assert %{
               aspect: :mappings,
               kind: :changed,
               subject: @mapping_uuid,
               option: "target-resource",
               from: %{"href" => "https://example.org/tgt.json"},
               to: %{"href" => "https://example.org/tgt-v2.json"}
             } = change
    end

    test "the collection's version and provenance are compared, its uuid is not" do
      new =
        document()
        |> put_in(["mapping-collection", "metadata", "version"], "1.1.0")
        |> put_in(["mapping-collection", "provenance", "status"], "draft")
        |> put_in(["mapping-collection", "uuid"], "1a2b3c4d-5e6f-4a7b-8c9d-0e1f2a3b4c5d")

      assert {:ok, changes} = Mapping.diff(document(), new)

      assert Enum.map(changes, &{&1.aspect, &1.subject, &1.option, &1.from, &1.to}) == [
               {:collection, "provenance", "status", "complete", "draft"},
               {:collection, "version", nil, "1.0.0", "1.1.0"}
             ]
    end

    test "an added mapping is reported with each of its pairs" do
      second = %{
        "uuid" => "2c3d4e5f-6a7b-4c8d-9e0f-1a2b3c4d5e6f",
        "source-resource" => %{"type" => "catalog", "href" => "https://example.org/src.json"},
        "target-resource" => %{"type" => "profile", "href" => "https://example.org/other.json"},
        "maps" => [
          map_entry("3d4e5f6a-7b8c-4d9e-8f0a-1b2c3d4e5f6a", "equal-to", ["SRC-1"], ["TGT-1"])
        ]
      }

      new = update_in(document(), ["mapping-collection", "mappings"], &(&1 ++ [second]))

      assert {:ok, [mapping, pair]} = Mapping.diff(document(), new)

      assert %{aspect: :mappings, kind: :added, subject: "2c3d4e5f-6a7b-4c8d-9e0f-1a2b3c4d5e6f"} =
               mapping

      refute Map.has_key?(mapping.to, "maps")

      # The same control ids under another mapping are another pair.
      assert %{aspect: :pairs, kind: :added, subject: %{mapping: "2c3d4e5f" <> _}} = pair
    end

    test "the same two documents always give the same list" do
      new =
        document()
        |> update_maps(&Enum.reverse/1)
        |> update_map(0, &Map.put(&1, "relationship", "equal-to"))
        |> put_in(["mapping-collection", "metadata", "version"], "2.0.0")

      {:ok, first} = Mapping.diff(document(), new)
      {:ok, again} = Mapping.diff(Jason.encode!(document()), Jason.encode!(new))

      assert first == again
      assert [%{aspect: :collection} | _] = first
    end

    test "a side parse/1 refuses is refused, naming the side" do
      assert {:error, "old: not valid JSON: " <> _} = Mapping.diff("{", document())

      assert {:error, "new: the document has no \"mapping-collection\" object"} =
               Mapping.diff(document(), %{})

      no_relationship = update_map(document(), 0, &Map.delete(&1, "relationship"))

      assert {:error, "new: mappings[0].maps[0]: \"relationship\" is missing" <> _} =
               Mapping.diff(document(), no_relationship)

      {:ok, parsed} = Mapping.parse(document())
      assert {:error, "old: " <> _} = Mapping.diff(parsed, document())
    end

    test "a pair stated by two maps of one mapping is refused, not picked" do
      twice =
        update_maps(
          document(),
          &(&1 ++
              [
                map_entry("4e5f6a7b-8c9d-4e0f-9a1b-2c3d4e5f6a7b", "equal-to", ["SRC-2"], ["TGT-1"])
              ])
        )

      assert {:error,
              "new: mappings[0]: the pair control SRC-2 to control TGT-1 is stated more than once"} =
               Mapping.diff(document(), twice)

      assert {:error, "old: " <> _} = Mapping.diff(twice, document())
    end

    test "a mapping uuid used twice is refused" do
      [mapping] = document()["mapping-collection"]["mappings"]
      doubled = put_in(document(), ["mapping-collection", "mappings"], [mapping, mapping])

      assert {:error, "new: mappings[1]: the uuid " <> _} = Mapping.diff(document(), doubled)
    end
  end
end
