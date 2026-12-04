# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.Oscal.Schema do
  @moduledoc """
  NIST's OSCAL JSON schemas as the package vendors them in `priv/oscal/<version>/`,
  read at compile time and checked with JSV (an optional dependency) at run time.

  Each definition in a NIST schema repeats its own location as its `$id`
  (`"#/definitions/<name>"`), which JSV refuses as an identifier. `prepare!/2` drops an
  `$id` only where it equals the definition's own location, which changes nothing it
  resolves to; any other `$id` raises. The file itself is never edited.
  """

  # JSV is an optional dependency: validate/3 checks for it at run time.
  @compile {:no_warn_undefined, JSV}

  @doc """
  The decoded schema at `path`, with each definition's self-referencing `$id` removed.
  Raises `CompileError` for any other `$id`. Called from a module attribute, so the
  schema is read once, when the calling module compiles.
  """
  @spec prepare!(Path.t()) :: map()
  def prepare!(path) do
    path
    |> File.read!()
    |> Jason.decode!()
    |> Map.update!("definitions", fn definitions ->
      Map.new(definitions, fn
        {name, %{"$id" => id} = definition} ->
          if id != "#/definitions/" <> name do
            raise CompileError, description: "unexpected $id #{id} on #{name} in #{path}"
          end

          {name, Map.delete(definition, "$id")}

        other ->
          other
      end)
    end)
  end

  @doc """
  Validates `document` against `schema` (from `prepare!/1`). Returns `:ok`, or
  `{:error, errors}` where `errors` is JSV's normalized error map
  (`JSV.normalize_error/1`).

  `owner` is the module whose schema this is: the built schema is kept in
  `:persistent_term` under it, so it is built once, on the first call. Raises a
  `RuntimeError` naming `caller` when the optional `:jsv` dependency is missing.
  """
  @spec validate(map(), map(), module(), String.t()) :: :ok | {:error, map()}
  def validate(document, schema, owner, caller) do
    case JSV.validate(document, root(schema, owner, caller)) do
      {:ok, _} -> :ok
      {:error, error} -> {:error, JSV.normalize_error(error)}
    end
  end

  defp root(schema, owner, caller) do
    key = {owner, :schema_root}

    case :persistent_term.get(key, nil) do
      nil ->
        unless Code.ensure_loaded?(JSV) do
          raise "#{caller} needs the optional :jsv " <>
                  ~s(dependency: add {:jsv, "~> 0.26"} to your mix.exs deps.)
        end

        root = JSV.build!(schema, formats: true)
        :persistent_term.put(key, root)
        root

      root ->
        root
    end
  end
end
