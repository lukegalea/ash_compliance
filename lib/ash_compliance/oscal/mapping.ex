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

  ## Comparing two versions

  `diff/2` compares two versions of a collection pair by pair: each source item and target
  item a map relates, within its mapping. A reviewer sees which pairs were added or
  removed and, for a pair in both, what changed in what the document says about it (its
  relationship, remarks, properties). A pair moving to another map, or the maps and
  mappings being reordered, is not a change.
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

  @type pair :: %{mapping: String.t(), source: item(), target: item()}
  @typedoc "One change between two versions of a collection; see `diff/2`."
  @type change :: %{
          aspect: :collection | :mappings | :pairs,
          kind: :added | :removed | :changed,
          subject: String.t() | pair(),
          option: String.t() | nil,
          from: term(),
          to: term()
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

  @doc """
  What changed from `old` to `new`, two versions of a mapping collection: decoded documents
  or their JSON text, what `parse/1` takes. Returns `{:ok, changes}`, or `{:error, message}`
  when either side is not a collection `parse/1` reads (the message starts with `old: ` or
  `new: `) or is ambiguous (see below).

  The documents are compared, not their parses, so remarks and properties that `parse/1`
  does not keep are compared too. Three aspects, in this order:

    * **`:collection`**: its `metadata.version` (subject `"version"`) and its `provenance`
      (subject `"provenance"`, one change per provenance field). The collection's uuid and
      the rest of its metadata are not compared: OSCAL gives a revised document a new uuid.
    * **`:mappings`**: each mapping by its uuid, which OSCAL keeps across revisions. A
      mapping added or removed, and for one in both, each field that changed, the maps
      aside: `source-resource` and `target-resource` (so a mapping now pointing at another
      version of a catalog is reported), `method`, `status`, `props`, `remarks` and the rest.
    * **`:pairs`**: each source and target item a map relates, keyed by its mapping's uuid
      and the two items' `type` and `id-ref`. A pair added or removed, and for one in both,
      each part of what its map says that changed: `relationship`, `ns`, `qualifiers`,
      `confidence-score`, `coverage`, `matching-rationale`, `props`, `links`, `remarks`,
      and `source` or `target` for the item's own `props`, `links` and `remarks`. A map's
      uuid and grouping are not compared.

  A change is a plain map, as in `AshCompliance.RuleSet.Diff`:

      %{
        aspect: :pairs,
        kind: :changed,
        subject: %{mapping: "<mapping uuid>",
                   source: %{type: "control", id: "A.5.15"},
                   target: %{type: "control", id: "CC6.1"}},
        option: "relationship",
        from: "equal-to",
        to: "subset-of"
      }

  `subject` is the mapping's uuid for `:mappings`, and `"version"` or `"provenance"` for
  `:collection`. `option` is the field that changed, or `nil` for an addition, a removal or
  the version. `from` and `to` are the values as the document states them; for an added or
  removed pair, the whole of what its map says about it, and for a mapping, its fields
  without its maps. Values are compared whole, so reordering a list of properties is a
  change.

  Changes are sorted by aspect, then subject, so the same two documents always give the
  same list, and a collection compared with itself gives `[]`. An empty list means nothing
  compared changed; compare `sha256` to know whether the documents are identical.

  A collection that states a pair in two maps of one mapping, or uses one mapping uuid
  twice, has no single statement to compare: `diff/2` refuses it, naming the pair or uuid,
  rather than pick one.
  """
  @spec diff(map() | String.t(), map() | String.t()) :: {:ok, [change()]} | {:error, String.t()}
  def diff(old, new) do
    with {:ok, old} <- comparable(old, "old"),
         {:ok, new} <- comparable(new, "new") do
      {:ok,
       keyed(:collection, old.collection, new.collection) ++
         keyed(:mappings, old.mappings, new.mappings) ++
         keyed(:pairs, old.pairs, new.pairs)}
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

  # --- comparing -------------------------------------------------------------

  # One side of a diff. The document is parsed first, so it has every part parse/1 needs;
  # what is compared is then read from the document itself, which keeps the remarks and
  # properties the parse drops.
  defp comparable(json, side) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, document} -> comparable(document, side)
      {:error, error} -> {:error, "#{side}: not valid JSON: " <> Exception.message(error)}
    end
  end

  defp comparable(document, side) do
    case parse(document) do
      {:ok, _mapping} -> comparable_parts(document["mapping-collection"], side)
      {:error, message} -> {:error, "#{side}: " <> message}
    end
  end

  defp comparable_parts(collection, side) do
    parts =
      %{"version" => collection["metadata"]["version"], "provenance" => collection["provenance"]}
      |> Map.reject(fn {_part, value} -> is_nil(value) end)

    # parse/1 has checked the shape: "mappings" is one mapping object or a non-empty list.
    collection["mappings"]
    |> List.wrap()
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, %{}, %{}}, fn {mapping, i}, {:ok, mappings, pairs} ->
      uuid = mapping["uuid"]
      at = "#{side}: mappings[#{i}]"

      if Map.has_key?(mappings, uuid) do
        {:halt, {:error, "#{at}: the uuid #{uuid} is used by another mapping"}}
      else
        case mapping_pairs(mapping, uuid, at, pairs) do
          {:ok, pairs} ->
            {:cont, {:ok, Map.put(mappings, uuid, Map.drop(mapping, ["uuid", "maps"])), pairs}}

          {:error, _} = error ->
            {:halt, error}
        end
      end
    end)
    |> case do
      {:ok, mappings, pairs} -> {:ok, %{collection: parts, mappings: mappings, pairs: pairs}}
      {:error, _} = error -> error
    end
  end

  # Every (source, target) pair the mapping's maps relate, each with what its map says about
  # it: the map without its uuid and items, plus each item's own props, links and remarks.
  defp mapping_pairs(mapping, uuid, at, pairs) do
    mapping["maps"]
    |> Enum.flat_map(fn entry ->
      statement = Map.drop(entry, ["uuid", "sources", "targets"])

      for source <- entry["sources"], target <- entry["targets"] do
        {%{mapping: uuid, source: pair_item(source), target: pair_item(target)},
         statement |> put_item_details("source", source) |> put_item_details("target", target)}
      end
    end)
    |> Enum.reduce_while({:ok, pairs}, fn {key, value}, {:ok, pairs} ->
      if Map.has_key?(pairs, key),
        do: {:halt, {:error, "#{at}: #{describe_pair(key)} is stated more than once"}},
        else: {:cont, {:ok, Map.put(pairs, key, value)}}
    end)
  end

  defp pair_item(item), do: %{type: item["type"], id: item["id-ref"]}

  defp put_item_details(statement, key, item) do
    case Map.drop(item, ["type", "id-ref"]) do
      details when map_size(details) == 0 -> statement
      details -> Map.put(statement, key, details)
    end
  end

  defp describe_pair(%{source: source, target: target}),
    do: "the pair #{source.type} #{source.id} to #{target.type} #{target.id}"

  # The changes between two maps of subjects under `aspect`: subjects added and removed,
  # and for one in both, each field whose value differs (a value that is not a map is
  # compared whole).
  defp keyed(aspect, old, new) do
    old
    |> Map.keys()
    |> Kernel.++(Map.keys(new))
    |> Enum.uniq()
    |> Enum.sort_by(&sort_key/1)
    |> Enum.flat_map(fn subject ->
      case {Map.fetch(old, subject), Map.fetch(new, subject)} do
        {:error, {:ok, value}} -> [change(aspect, :added, subject, nil, nil, value)]
        {{:ok, value}, :error} -> [change(aspect, :removed, subject, nil, value, nil)]
        {{:ok, same}, {:ok, same}} -> []
        {{:ok, from}, {:ok, to}} -> fields(aspect, subject, from, to)
      end
    end)
  end

  defp sort_key(%{mapping: mapping, source: source, target: target}),
    do: {mapping, source.id, source.type, target.id, target.type}

  defp sort_key(subject), do: subject

  defp fields(aspect, subject, %{} = from, %{} = to) do
    from
    |> Map.keys()
    |> Kernel.++(Map.keys(to))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.flat_map(fn field ->
      case {Map.get(from, field), Map.get(to, field)} do
        {same, same} -> []
        {old, new} -> [change(aspect, :changed, subject, field, old, new)]
      end
    end)
  end

  defp fields(aspect, subject, from, to), do: [change(aspect, :changed, subject, nil, from, to)]

  defp change(aspect, kind, subject, option, from, to),
    do: %{aspect: aspect, kind: kind, subject: subject, option: option, from: from, to: to}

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
