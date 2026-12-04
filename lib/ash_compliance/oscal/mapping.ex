# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.Oscal.Mapping do
  @moduledoc """
  An OSCAL 1.2.3 mapping collection, read as data: which controls of one catalog or
  profile relate to which controls of another, and how.

  OSCAL 1.2 added the control mapping model for this. Each map relates a set of source
  controls (or control statements) to a set of target controls with one of the set-theory
  relationships of NIST IR 8477: `equivalent-to`, `equal-to`, `subset-of`, `superset-of`,
  `intersects-with` or `no-relationship`. A host that evidences one framework's controls
  and is asked about another's (an ISO/IEC 27001 control, a GDPR article) follows a
  mapping from the asked control to the evidenced ones.

      {:ok, mapping} = AshCompliance.Oscal.Mapping.parse(document)

      AshCompliance.Oscal.Mapping.targets(mapping, "A.5.15")
      #=> [%{id: "CC6.1", type: "control", relationship: "intersects-with",
      #      mapping: "<mapping uuid>", map: "<map uuid>"}]

  ## What is read

  A tolerant subset of the model: the collection's `uuid`, `metadata.title` and
  `metadata.version`, and for each mapping its `uuid`, `source-resource` and
  `target-resource` (`type` and `href`), and its maps (`uuid`, `relationship`, `sources`
  and `targets`, each item a `type` of `control` or `statement` and an `id-ref`).
  Everything else (provenance, qualifiers, confidence, coverage, gap summaries) is kept
  only in the document. `validate/1` checks the whole document against NIST's schema.

  A document without one of those parts is refused, never repaired. A relationship outside
  the six above is refused unless the map declares its own namespace (`ns`), as the model
  allows.

  ## No relationship is not a mapping

  A `no-relationship` map records that someone compared the controls and found no overlap.
  It stays in `maps`, and `targets/2` and `sources/2` never return it.

  ## Identity

  `sha256` is the SHA-256 of the whole document encoded with its object keys sorted, so the
  same content always has the same hash, and `version` is its `metadata.version`. Storing a
  mapping is the host's: like the control file, it is a document the host versions, and
  nothing here writes.
  """

  alias AshCompliance.Oscal.Schema

  @oscal_version "1.2.3"
  @relationships ~w(equivalent-to equal-to subset-of superset-of intersects-with no-relationship)
  @item_types ~w(control statement)
  @resource_types ~w(catalog profile)
  @oscal_ns "http://csrc.nist.gov/ns/oscal"

  @schema_path Path.expand(
                 "../../../priv/oscal/#{@oscal_version}/oscal_mapping_schema.json",
                 __DIR__
               )
  @external_resource @schema_path
  @schema Schema.prepare!(@schema_path)

  @enforce_keys [:uuid, :title, :version, :sha256, :mappings]
  defstruct @enforce_keys

  @type item :: %{type: String.t(), id: String.t()}
  @type map_entry :: %{
          uuid: String.t(),
          relationship: String.t(),
          sources: [item()],
          targets: [item()]
        }
  @type resource :: %{type: String.t(), href: String.t()}
  @type mapping :: %{
          uuid: String.t(),
          source: resource(),
          target: resource(),
          maps: [map_entry()]
        }
  @type t :: %__MODULE__{
          uuid: String.t(),
          title: String.t(),
          version: String.t(),
          sha256: String.t(),
          mappings: [mapping()]
        }
  @type related :: %{
          id: String.t(),
          type: String.t(),
          relationship: String.t(),
          mapping: String.t(),
          map: String.t()
        }

  @doc "The OSCAL version whose schema `validate/1` checks against."
  @spec oscal_version() :: String.t()
  def oscal_version, do: @oscal_version

  @doc "The relationships of the OSCAL namespace, in the model's order."
  @spec relationships() :: [String.t()]
  def relationships, do: @relationships

  @doc """
  Reads a mapping collection: a decoded document (`%{"mapping-collection" => ...}`) or
  its JSON text. Returns `{:ok, mapping}` or `{:error, message}` naming the first part
  that is missing or malformed.
  """
  @spec parse(map() | String.t()) :: {:ok, t()} | {:error, String.t()}
  def parse(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, document} -> parse(document)
      {:error, error} -> {:error, "not valid JSON: " <> Exception.message(error)}
    end
  end

  def parse(%{"mapping-collection" => %{} = collection} = document) do
    with {:ok, uuid} <- string(collection, "uuid", "mapping-collection"),
         {:ok, metadata} <- object(collection, "metadata", "mapping-collection"),
         {:ok, title} <- string(metadata, "title", "metadata"),
         {:ok, version} <- string(metadata, "version", "metadata"),
         {:ok, mappings} <- mappings(collection["mappings"]) do
      {:ok,
       %__MODULE__{
         uuid: uuid,
         title: title,
         version: version,
         sha256: sha256(document),
         mappings: mappings
       }}
    end
  end

  def parse(_document), do: {:error, "the document has no \"mapping-collection\" object"}

  @doc """
  Validates `document` against NIST's OSCAL #{@oscal_version} mapping JSON schema,
  vendored unchanged in the package's `priv/oscal/#{@oscal_version}/`. Returns `:ok`, or
  `{:error, errors}`: JSV's normalized error map.

  Needs the optional `:jsv` dependency, and raises a `RuntimeError` saying so without it.
  """
  @spec validate(map()) :: :ok | {:error, map()}
  def validate(document),
    do: Schema.validate(document, @schema, __MODULE__, "#{inspect(__MODULE__)}.validate/1")

  @doc """
  The controls `source_id` maps to, across every mapping in the collection, in document
  order. Each carries the relationship as the map states it (source to target) and the
  uuids of its mapping and map. `no-relationship` maps are never returned.
  """
  @spec targets(t(), String.t()) :: [related()]
  def targets(%__MODULE__{} = mapping, source_id) when is_binary(source_id),
    do: related(mapping, source_id, :sources, :targets)

  @doc """
  The controls that map to `target_id`: `targets/2` read the other way. The relationship
  is still the one the map states from its sources to its targets, so a `subset-of` here
  means the returned source is a subset of `target_id`.
  """
  @spec sources(t(), String.t()) :: [related()]
  def sources(%__MODULE__{} = mapping, target_id) when is_binary(target_id),
    do: related(mapping, target_id, :targets, :sources)

  defp related(mapping, id, from, to) do
    for m <- mapping.mappings,
        entry <- m.maps,
        entry.relationship != "no-relationship",
        Enum.any?(Map.fetch!(entry, from), &(&1.id == id)),
        item <- Map.fetch!(entry, to) do
      %{
        id: item.id,
        type: item.type,
        relationship: entry.relationship,
        mapping: m.uuid,
        map: entry.uuid
      }
    end
  end

  # --- reading ---------------------------------------------------------------

  # The model allows one mapping object or a list of them.
  defp mappings(%{} = one), do: mappings([one])

  defp mappings([_ | _] = list) do
    list
    |> Enum.with_index()
    |> collect(fn {m, i} -> mapping(m, "mappings[#{i}]") end)
  end

  defp mappings(_), do: {:error, "mapping-collection: \"mappings\" is missing or empty"}

  defp mapping(%{} = m, at) do
    with {:ok, uuid} <- string(m, "uuid", at),
         {:ok, source} <- resource(m, "source-resource", at),
         {:ok, target} <- resource(m, "target-resource", at),
         {:ok, maps} <- maps(m["maps"], at) do
      {:ok, %{uuid: uuid, source: source, target: target, maps: maps}}
    end
  end

  defp mapping(_m, at), do: {:error, "#{at}: not an object"}

  defp resource(m, key, at) do
    with {:ok, r} <- object(m, key, at),
         {:ok, type} <- string(r, "type", "#{at}.#{key}"),
         :ok <- one_of(type, @resource_types, "#{at}.#{key}.type"),
         {:ok, href} <- string(r, "href", "#{at}.#{key}") do
      {:ok, %{type: type, href: href}}
    end
  end

  defp maps([_ | _] = list, at) do
    list
    |> Enum.with_index()
    |> collect(fn {entry, i} -> map_entry(entry, "#{at}.maps[#{i}]") end)
  end

  defp maps(_, at), do: {:error, "#{at}: \"maps\" is missing or empty"}

  defp map_entry(%{} = entry, at) do
    with {:ok, uuid} <- string(entry, "uuid", at),
         {:ok, relationship} <- string(entry, "relationship", at),
         :ok <- relationship(relationship, Map.get(entry, "ns", @oscal_ns), at),
         {:ok, sources} <- items(entry["sources"], "#{at}.sources"),
         {:ok, targets} <- items(entry["targets"], "#{at}.targets") do
      {:ok, %{uuid: uuid, relationship: relationship, sources: sources, targets: targets}}
    end
  end

  defp map_entry(_entry, at), do: {:error, "#{at}: not an object"}

  defp relationship(value, @oscal_ns, at), do: one_of(value, @relationships, "#{at}.relationship")
  defp relationship(_value, _own_ns, _at), do: :ok

  defp items([_ | _] = list, at) do
    list
    |> Enum.with_index()
    |> collect(fn {item, i} -> item(item, "#{at}[#{i}]") end)
  end

  defp items(_, at), do: {:error, "#{at}: missing or empty"}

  defp item(%{} = item, at) do
    with {:ok, type} <- string(item, "type", at),
         :ok <- one_of(type, @item_types, "#{at}.type"),
         {:ok, id} <- string(item, "id-ref", at) do
      {:ok, %{type: type, id: id}}
    end
  end

  defp item(_item, at), do: {:error, "#{at}: not an object"}

  defp collect(indexed, fun) do
    Enum.reduce_while(indexed, {:ok, []}, fn element, {:ok, acc} ->
      case fun.(element) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  defp object(map, key, at) do
    case Map.get(map, key) do
      %{} = value -> {:ok, value}
      _ -> {:error, "#{at}: \"#{key}\" is missing or not an object"}
    end
  end

  defp string(map, key, at) do
    case Map.get(map, key) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:error, "#{at}: \"#{key}\" is missing or not a string"}
    end
  end

  defp one_of(value, allowed, at) do
    if value in allowed,
      do: :ok,
      else: {:error, "#{at}: #{inspect(value)} is not one of #{Enum.join(allowed, ", ")}"}
  end

  # --- identity --------------------------------------------------------------

  defp sha256(document) do
    document
    |> canonical()
    |> Jason.encode!()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp canonical(%{} = map),
    do:
      map
      |> Enum.sort()
      |> Enum.map(fn {k, v} -> {k, canonical(v)} end)
      |> Jason.OrderedObject.new()

  defp canonical(list) when is_list(list), do: Enum.map(list, &canonical/1)
  defp canonical(value), do: value
end
