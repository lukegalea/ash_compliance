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
end
