defmodule Pbwire do
  @moduledoc """
  Fast Protobuf encoder/decoder for Elixir: `elixir-protobuf` structs in,
  `elixir-protobuf` structs out, wire bytes identical to the official
  runtime.

  The structs stay exactly as `protoc-gen-elixir` generates them; only the
  codec is swapped. Load the schema once, then encode and decode:

      ok = Pbwire.load_schema([MyApp.Person])
      bin = Pbwire.encode(%MyApp.Person{name: "alice", id: 1})
      %MyApp.Person{} = Pbwire.decode(bin, MyApp.Person)

  Underneath, `Pbwire.Schema` translates the generated
  `__message_props__/0` into the defs the `:pbwire` Erlang NIF consumes
  (the same NIF and C core as `bindings/erlang`), and this module translates
  structs to the record tuples the NIF encodes and back. No field numbers,
  wire types or presence rules are re-derived here: they all come from the
  generated modules.

  The schema cache is global to the BEAM node (it lives in the NIF), so one
  VM holds one schema: two applications with different `.proto` schemas
  need separate nodes, exactly like the Erlang binding.

  `load_schema/2` and `purge_schema/0` publish the struct specs and the NIF
  cache as two separate stores, so call them at startup (or with no encoder
  running): swapping the schema while another process sits between its spec
  lookup and its NIF call can encode against the new cache with old fields.
  """

  alias Pbwire.Schema

  @specs_key {Schema, :specs}

  @doc """
  Loads the schema for `modules` (plus every message and enum they
  reference), replacing any schema loaded before.

  Options are passed to `:pbwire.set_opts/1` before loading:

    * `:with_utf8` (default `true`) — accept non-Latin-1 UTF-8 in string
      fields when encoding. Elixir strings are UTF-8, so this stays on
      unless you need the Erlang default (`false`).
    * `:string_as_list` — when `true`, decode string fields as charlists
      instead of binaries. Leave it off: Elixir strings are binaries.
    * `:retain_cap` — resident encode-buffer ceiling per scheduler, like
      the C core's retain cap (1 MiB default when unset, 0 keeps nothing).
    * `:max_bytes` — reject `:pbwire.decode/2` inputs larger than this many
      bytes, like the C core's `pbw_limits.max_bytes` (0/unset: no cap).
    * `:max_depth` — reject `:pbwire.decode/2` inputs nested deeper than this
      many messages, like `pbw_limits.max_depth` (0/unset: built-in caps only).

  Raises `ArgumentError` when a module is not an `elixir-protobuf` generated
  module or carries a field this binding does not cover.
  """
  @spec load_schema([module()], keyword()) :: :ok
  def load_schema(modules, opts \\ []) when is_list(modules) do
    case Schema.build(modules) do
      {:ok, {defs, specs}} ->
        :ok = :pbwire.set_opts(Schema.nif_opts(opts))
        :ok = :pbwire.load_cache(defs)
        :persistent_term.put(@specs_key, specs)
        :ok

      {:error, reason} ->
        raise ArgumentError, "Pbwire.load_schema/2: #{reason}"
    end
  end

  @doc """
  Forgets the loaded schema. Later `encode/1` / `decode/2` calls raise until
  `load_schema/2` runs again.
  """
  @spec purge_schema() :: :ok
  def purge_schema do
    :persistent_term.erase(@specs_key)
    :pbwire.purge_cache()
  end

  @doc """
  Encodes a struct to protobuf wire format, byte-identical to
  `Protobuf.encode/1`.

  Raises when no schema is loaded for the struct's module, or when a value
  does not fit its field (for example a missing `required` field). Also
  raises `ArgumentError` when the struct carries extensions or unknown
  fields: the tuple form has no storage for them (extensions are not
  covered by this binding), and dropping them silently would lose data
  the oracle would write.
  """
  @spec encode(struct()) :: binary()
  def encode(%mod{} = struct) do
    :pbwire.encode(to_tuple(fetch!(mod), struct))
  end

  @doc """
  Decodes wire bytes into a struct, equal to
  `Protobuf.Decoder.decode(bin, module, [])`.

  Unknown fields are dropped (the tuple form the NIF decodes to has no
  storage for them, same as the Erlang binding); the decoded struct carries
  `__unknown_fields__: []`.
  """
  @spec decode(binary(), module()) :: struct()
  def decode(binary, module) when is_binary(binary) and is_atom(module) do
    from_tuple(fetch!(module), :pbwire.decode(binary, module))
  end

  @doc "`load_schema/2` followed by `encode/1`."
  @spec encode_msg(struct(), [module()]) :: binary()
  def encode_msg(%_{} = struct, modules) when is_list(modules) do
    :ok = load_schema(modules)
    encode(struct)
  end

  @doc "`load_schema/2` followed by `decode/2`."
  @spec decode_msg(binary(), module(), [module()]) :: struct()
  def decode_msg(binary, module, modules) when is_list(modules) do
    :ok = load_schema(modules ++ [module])
    decode(binary, module)
  end

  @doc """
  Encodes a struct with length-delimited framing: a varint length prefix
  followed by the message bytes (what the C core's `pbw_encode_delimited`
  writes). Decodes with `decode_delimited/2`.
  """
  @spec encode_delimited(struct()) :: binary()
  def encode_delimited(%_{} = struct) do
    bin = encode(struct)
    <<encode_varint(byte_size(bin))::binary, bin::binary>>
  end

  @doc """
  Decodes one length-delimited frame (see `encode_delimited/1`), returning
  the struct and the remaining bytes, so concatenated frames decode with
  repeated calls.

  A truncated prefix or frame raises the input binary (an `ErlangError`,
  like malformed wire data in `decode/2`).
  """
  @spec decode_delimited(binary(), module()) :: {struct(), binary()}
  def decode_delimited(binary, module) when is_binary(binary) and is_atom(module) do
    {len, rest} = decode_varint!(binary)

    case rest do
      <<frame::binary-size(^len), rest2::binary>> -> {decode(frame, module), rest2}
      _ -> :erlang.error(binary)
    end
  end

  @doc """
  Encodes a struct with map entries sorted by key, so equal structs encode
  to equal bytes regardless of map insertion order (what the C core's
  `pbw_encode_deterministic` does for maps; non-map fields encode exactly
  as `encode/1` writes them, so repeated-field order is kept). Key order
  matches the core: strings compare byte-wise, signed integer keys compare
  signed, every other key compares unsigned.
  """
  @spec encode_deterministic(struct()) :: binary()
  def encode_deterministic(%mod{} = struct) do
    spec = fetch!(mod)
    :pbwire.encode(sort_tuple(spec, to_tuple(spec, struct)))
  end

  # -- struct -> tuple -------------------------------------------------

  defp fetch!(mod) do
    case :persistent_term.get(@specs_key, %{}) do
      %{^mod => spec} ->
        spec

      _ ->
        raise ArgumentError,
              "Pbwire: no schema loaded for #{inspect(mod)}, call Pbwire.load_schema/1 first"
    end
  end

  # An enum spec in the table has no fields; encoding its struct must say so
  # instead of handing the NIF a bare {mod} tuple to reject.
  defp to_tuple(%{enum_values: values, mod: mod}, _struct) when is_map(values) do
    raise ArgumentError, "Pbwire.encode/1: #{inspect(mod)} is an enum, not a message"
  end

  defp to_tuple(%{name: name, fields: fields} = spec, struct) do
    # Extensions and unknown fields live outside the declared fields; the
    # oracle writes both, the tuple form cannot carry either. Refuse loudly
    # instead of silently dropping data.
    extensions = Map.get(struct, :__pb_extensions__)
    unknown_fields = Map.get(struct, :__unknown_fields__)

    cond do
      is_map(extensions) and map_size(extensions) > 0 ->
        raise ArgumentError,
              "Pbwire.encode/1: extensions are not supported by this binding (#{inspect(name)})"

      is_list(unknown_fields) and unknown_fields != [] ->
        raise ArgumentError,
              "Pbwire.encode/1: struct carries unknown fields the oracle would re-encode (#{inspect(name)}); decode with Pbwire.decode/2 to drop them explicitly"

      true ->
        :ok
    end

    values = Enum.map(fields, &encode_field(&1, Map.fetch!(struct, field_key(&1)), spec))
    List.to_tuple([name | values])
  end

  defp field_key(%{kind: {:oneof, group, _}}), do: group
  defp field_key(%{key: key}), do: key

  defp encode_field(
         %{occurrence: :repeated, kind: {:map_entry, entry, _, val_kind}},
         value,
         spec
       ) do
    items = if is_map(value), do: Map.to_list(value), else: value || []

    Enum.map(items, fn {k, v} ->
      {entry, encode_map_key(k), encode_map_value(val_kind, v, spec)}
    end)
  end

  # elixir-protobuf skips nil elements of a repeated message field (a nil
  # embedded message is absent); nil scalar/enum elements stay errors.
  defp encode_field(%{occurrence: :repeated, kind: {:message, _} = kind}, value, spec) do
    (value || []) |> Enum.reject(&is_nil/1) |> Enum.map(&encode_value(kind, &1, spec))
  end

  defp encode_field(%{occurrence: :repeated, kind: kind}, value, spec) do
    Enum.map(value || [], &encode_value(kind, &1, spec))
  end

  defp encode_field(%{kind: {:oneof, _, _}}, nil, _spec), do: :undefined

  defp encode_field(%{kind: {:oneof, _, members}}, {member, value}, spec) do
    case Enum.find(members, &(&1.key == member)) do
      nil -> raise ArgumentError, "Pbwire.encode/1: unknown oneof member #{inspect(member)}"
      # elixir-protobuf treats {member, nil} as an unset oneof for every
      # member type; the NIF rejects {:member, :undefined}, so drop it here.
      _ when is_nil(value) -> :undefined
      %{kind: kind} -> {member, encode_value(kind, value, spec)}
    end
  end

  defp encode_field(%{kind: {:oneof, _, _}}, value, _spec) do
    raise ArgumentError,
          "Pbwire.encode/1: oneof value must be nil or {member, value}, got #{inspect(value)}"
  end

  # proto2 omission rule, mirroring elixir-protobuf: a singular optional
  # field holding its custom default is not written (implicit zeros are
  # still written; required fields always are).
  defp encode_field(%{occurrence: :optional, kind: kind, default: default} = field, value, spec)
       when not is_nil(default) and (elem(kind, 0) == :scalar or elem(kind, 0) == :enum) do
    if value == default, do: :undefined, else: encode_value(field.kind, value, spec)
  end

  # Required presence is enforced here, not by the NIF: the NIF defs carry
  # required fields as :optional so an absent required field decodes to
  # :undefined (mapped to nil, like the oracle) instead of a zero value the
  # NIF materializes for required fields. A nil/:undefined required value
  # never reaches the wire.
  defp encode_field(%{occurrence: :required, kind: kind, key: key}, value, spec) do
    case encode_value(kind, value, spec) do
      :undefined -> :erlang.error(key)
      encoded -> encoded
    end
  end

  defp encode_field(%{kind: kind}, value, spec), do: encode_value(kind, value, spec)

  defp encode_value({:scalar, type}, nil, _spec), do: scalar_absent(type)
  defp encode_value({:scalar, type}, value, _spec), do: encode_scalar(type, value)
  defp encode_value({:enum, _}, nil, _spec), do: :undefined
  defp encode_value({:enum, mod}, value, _spec), do: canonical_enum(mod, value)
  defp encode_value({:message, _}, nil, _spec), do: :undefined

  defp encode_value({:message, mod}, %_{} = value, _spec) do
    # A struct of the wrong module has no business in this field even when
    # its keys happen to line up: the oracle rejects it, and so do we.
    if value.__struct__ == mod do
      to_tuple(fetch!(mod), value)
    else
      raise ArgumentError,
            "Pbwire.encode/1: expected a #{inspect(mod)} struct, got #{inspect(value.__struct__)}"
    end
  end

  defp encode_value({:message, mod}, value, _spec) when not is_nil(value) do
    raise ArgumentError,
          "Pbwire.encode/1: expected a #{inspect(mod)} struct, got #{inspect(value)}"
  end

  # The NIF skips `:undefined` for singular optional/defaulty/oneof fields.
  defp scalar_absent(_type), do: :undefined

  # A nil key (and the charlist empty string) is an absent key in the
  # entry, byte-identical to the oracle; default-valued keys are omitted
  # by the NIF from the entry message's own presence, not here.
  defp encode_map_key(key) when key in [nil, []], do: :undefined
  defp encode_map_key(key), do: key

  # A nil scalar/enum/message map value encodes as an absent value in the
  # entry, byte-identical to the oracle's key-only entry. A nil nested-map
  # value is the exception: it stays an empty entry list (the
  # {:map_entry, ...} clause below), which the NIF also writes as a
  # key-only outer entry.
  defp encode_map_value({:message, _}, nil, _spec), do: :undefined
  defp encode_map_value({:scalar, _}, nil, _spec), do: :undefined
  defp encode_map_value({:enum, _}, nil, _spec), do: :undefined
  defp encode_map_value({:message, _} = kind, value, spec), do: encode_value(kind, value, spec)
  defp encode_map_value({:scalar, type}, value, _spec), do: encode_scalar(type, value)
  defp encode_map_value({:enum, mod}, value, _spec), do: canonical_enum(mod, value)

  defp encode_map_value({:map_entry, entry, _, inner_val}, value, spec) do
    items = if is_map(value), do: Map.to_list(value), else: value || []

    Enum.map(items, fn {k, v} ->
      {entry, encode_map_key(k), encode_map_value(inner_val, v, spec)}
    end)
  end

  # Enum aliases share their canonical name's number; the NIF defs carry
  # only canonical names, so an alias atom is mapped to canonical here.
  # Integers (unknown enum numbers) and non-atom junk pass through for the
  # NIF to accept or reject.
  defp canonical_enum(mod, value) when is_atom(value) do
    case fetch!(mod) do
      %{enum_aliases: aliases} when is_map(aliases) -> Map.get(aliases, value, value)
      _ -> value
    end
  end

  defp canonical_enum(_mod, value), do: value

  defp encode_scalar(:string, value) when is_binary(value) or is_list(value), do: value
  defp encode_scalar(:bytes, value) when is_binary(value) or is_list(value), do: value
  defp encode_scalar(type, :negative_infinity) when type in [:float, :double], do: :"-infinity"
  defp encode_scalar(_type, value), do: value

  # -- tuple -> struct -------------------------------------------------

  # One pass over the record: the per-position tables (keys/flds) are built
  # once per module at schema load, so a decode indexes them instead of walking
  # two lists through Tuple.to_list + Enum.zip + Enum.map + a list concat. This
  # runs once per decoded message, nested ones included, so every field of every
  # message pays it.
  defp from_tuple(%{mod: mod, keys: keys, flds: flds} = spec, tuple) do
    # Record i+1 holds field i (element 0 is the type tag). A record shorter
    # than the field table keeps the struct defaults for the fields it does not
    # carry, like the zip this replaces.
    m = min(tuple_size(flds), tuple_size(tuple) - 1)
    struct(mod, tuple_pairs(spec, tuple, 0, m, keys, flds, []))
  end

  # Enum specs sit in the same table without keys/flds; naming one as the
  # decode target is a caller error, not a FunctionClauseError.
  defp from_tuple(%{mod: mod}, _tuple) do
    raise ArgumentError, "Pbwire.decode/2: #{inspect(mod)} is not a message module"
  end

  defp tuple_pairs(_spec, _tuple, j, m, _keys, _flds, acc) when j >= m, do: acc

  defp tuple_pairs(spec, tuple, j, m, keys, flds, acc) do
    field = elem(flds, j)
    value = decode_field(field, elem(tuple, j + 1), spec)
    tuple_pairs(spec, tuple, j + 1, m, keys, flds, [{elem(keys, j), value} | acc])
  end

  defp decode_field(%{kind: {:oneof, _, _}}, :undefined, _spec), do: nil

  defp decode_field(%{kind: {:oneof, _, members}}, {member, value}, spec) do
    case Enum.find(members, &(&1.key == member)) do
      nil -> {member, value}
      %{kind: kind} -> {member, decode_value(kind, value, spec)}
    end
  end

  defp decode_field(
         %{occurrence: :repeated, kind: {:map_entry, _, key_kind, val_kind}},
         values,
         spec
       )
       when is_list(values) do
    Map.new(values, fn {_entry, k, v} ->
      {decode_map_key(k, key_kind), decode_map_value(val_kind, v, spec)}
    end)
  end

  defp decode_field(%{occurrence: :repeated, kind: kind}, values, spec) when is_list(values) do
    Enum.map(values, &decode_value(kind, &1, spec))
  end

  defp decode_field(%{kind: _} = field, :undefined, spec), do: absent(field, spec)
  defp decode_field(%{kind: kind}, value, spec), do: decode_value(kind, value, spec)

  defp decode_value({:scalar, :string}, [], _spec), do: ""

  defp decode_value({:scalar, type}, :"-infinity", _spec) when type in [:float, :double],
    do: :negative_infinity

  defp decode_value({:scalar, _}, value, _spec), do: value
  defp decode_value({:enum, _}, value, _spec), do: value

  defp decode_value({:message, mod}, tuple, _spec) when is_tuple(tuple),
    do: from_tuple(fetch!(mod), tuple)

  # An absent key in an optional-presence entry arrives as :undefined;
  # like an absent scalar value (below) it decodes to the kind's zero.
  defp decode_map_key(:undefined, {:scalar, type}), do: scalar_zero(type, nil)
  defp decode_map_key([], {:scalar, :string}), do: ""
  defp decode_map_key(key, _kind), do: key

  defp decode_map_value({:message, mod}, tuple, _spec) when is_tuple(tuple),
    do: from_tuple(fetch!(mod), tuple)

  defp decode_map_value({:scalar, :string}, [], _spec), do: ""

  defp decode_map_value({:scalar, type}, :"-infinity", _spec) when type in [:float, :double],
    do: :negative_infinity

  defp decode_map_value({:map_entry, _, key_kind, inner_val}, values, spec)
       when is_list(values) do
    Map.new(values, fn {_entry, k, v} ->
      {decode_map_key(k, key_kind), decode_map_value(inner_val, v, spec)}
    end)
  end

  # An explicit entry message carries an absent value as :undefined; the
  # oracle reads an absent message/enum value as nil. Absent scalar
  # values are materialized by the NIF (0/""/zero enum name) and never
  # reach this fallback as :undefined in a proto3 entry.
  defp decode_map_value({:message, _}, :undefined, _spec), do: nil
  defp decode_map_value({:enum, _}, :undefined, _spec), do: nil
  defp decode_map_value({:scalar, type}, :undefined, _spec), do: scalar_zero(type, nil)
  defp decode_map_value(_kind, value, _spec), do: value

  # What an absent field decodes to. The NIF already materializes repeated
  # (`[]`), proto3 implicit-presence zeros and map-entry defaults; only the
  # `:undefined` cases need Elixir-side defaults.
  defp absent(%{kind: {:map_entry, _, _, _}}, _spec), do: %{}
  defp absent(%{kind: {:message, _}}, _spec), do: nil
  # A proto2 enum with a custom [default = ...] decodes to that default when
  # absent, like the scalar case below; this clause must precede the nil one.
  defp absent(%{kind: {:enum, _}, default: default}, _spec) when not is_nil(default),
    do: default

  defp absent(%{kind: {:enum, _}}, _spec), do: nil
  defp absent(%{occurrence: :repeated}, _spec), do: []
  defp absent(%{occurrence: :required}, _spec), do: nil
  defp absent(%{occurrence: :defaulty, kind: {:scalar, type}}, _spec), do: scalar_zero(type, nil)

  defp absent(%{kind: {:scalar, _}, default: default}, _spec) when not is_nil(default),
    do: default

  defp absent(_field, _spec), do: nil

  defp scalar_zero(type, _)
       when type in [
              :int32,
              :int64,
              :uint32,
              :uint64,
              :sint32,
              :sint64,
              :fixed32,
              :fixed64,
              :sfixed32,
              :sfixed64
            ],
       do: 0

  defp scalar_zero(:bool, _), do: false
  defp scalar_zero(type, _) when type in [:float, :double], do: 0.0
  defp scalar_zero(:string, _), do: ""
  defp scalar_zero(:bytes, _), do: <<>>

  # -- delimited framing -------------------------------------------------

  # Unsigned varint32, as the wire writes lengths.
  defp encode_varint(n) when is_integer(n) and n >= 0 do
    IO.iodata_to_binary(varint_iodata(n))
  end

  defp varint_iodata(n) when n < 128, do: <<n>>
  defp varint_iodata(n), do: [rem(n, 128) + 128, varint_iodata(div(n, 128))]

  # Strict varint32 like the core's length reader: at most five bytes,
  # nothing above bit 31. Anything else raises the whole input.
  defp decode_varint!(bin), do: decode_varint!(bin, 0, 0, bin)

  defp decode_varint!(<<byte, rest::binary>>, shift, acc, orig) when shift < 28 do
    val = acc + :erlang.bsl(:erlang.band(byte, 127), shift)

    if :erlang.band(byte, 128) == 0 do
      {val, rest}
    else
      decode_varint!(rest, shift + 7, val, orig)
    end
  end

  defp decode_varint!(<<byte, rest::binary>>, 28, acc, _orig) when byte < 16 do
    {acc + :erlang.bsl(byte, 28), rest}
  end

  defp decode_varint!(_bad, _shift, _acc, orig), do: :erlang.error(orig)

  # -- deterministic map ordering ----------------------------------------

  # Sorts map entries everywhere below an already-translated tuple.
  # Mirrors :pbwire.encode_deterministic/2: maps sort by key (byte-wise
  # for strings, signed for signed integers, unsigned otherwise) while
  # repeated order is preserved.
  defp sort_tuple(%{name: name, fields: fields}, tuple) do
    [_ | values] = Tuple.to_list(tuple)

    sorted =
      fields |> Enum.zip(values) |> Enum.map(fn {field, value} -> sort_field(field, value) end)

    List.to_tuple([name | sorted])
  end

  defp sort_field(%{kind: {:map_entry, _, key_kind, val_kind}}, values)
       when is_list(values) do
    sort_entries(values, key_kind, val_kind)
  end

  defp sort_field(%{occurrence: :repeated, kind: {:message, mod}}, values)
       when is_list(values) do
    Enum.map(values, &sort_tuple(fetch!(mod), &1))
  end

  defp sort_field(%{kind: {:message, mod}}, value) when is_tuple(value) do
    sort_tuple(fetch!(mod), value)
  end

  defp sort_field(%{kind: {:oneof, _, members}}, {member, value}) do
    case Enum.find(members, &(&1.key == member)) do
      nil -> {member, value}
      %{kind: kind} -> {member, sort_value(kind, value)}
    end
  end

  defp sort_field(_field, value), do: value

  defp sort_value({:map_entry, _, key_kind, val_kind}, values) when is_list(values) do
    sort_entries(values, key_kind, val_kind)
  end

  defp sort_value({:message, mod}, value) when is_tuple(value) do
    sort_tuple(fetch!(mod), value)
  end

  defp sort_value(_kind, value), do: value

  defp sort_map_value({:map_entry, _, key_kind, val_kind}, values) when is_list(values) do
    sort_entries(values, key_kind, val_kind)
  end

  defp sort_map_value({:message, mod}, value) when is_tuple(value) do
    sort_tuple(fetch!(mod), value)
  end

  defp sort_map_value(_kind, value), do: value

  # Stable sort: the index tag keeps duplicate keys in input order, so the
  # winner on decode (last value wins) is deterministic too. Entries are
  # explicit entry tuples {entry, key, value}.
  defp sort_entries(entries, key_kind, val_kind) do
    entries
    |> Enum.with_index(1)
    |> Enum.map(fn {{head, k, v}, i} ->
      {canon_key(k, key_kind), i, {head, k, sort_map_value(val_kind, v)}}
    end)
    |> Enum.sort()
    |> Enum.map(fn {_, _, e} -> e end)
  end

  # Canonical key for comparison, mirroring the core's map_key_cmp: strings
  # byte-wise, signed integers signed, everything else unsigned. An absent
  # key (:undefined, from a nil/[] key) compares as its kind's zero.
  defp canon_key(:undefined, {:scalar, :string}), do: ""
  defp canon_key(:undefined, {:scalar, _type}), do: 0
  defp canon_key(key, {:scalar, :string}) when is_binary(key), do: key
  defp canon_key(key, {:scalar, :string}) when is_list(key), do: :erlang.iolist_to_binary(key)
  defp canon_key(true, {:scalar, :bool}), do: 1
  defp canon_key(false, {:scalar, :bool}), do: 0

  defp canon_key(key, {:scalar, type}) when is_integer(key) do
    if signed_key?(type), do: key, else: :erlang.band(key, key_mask(type))
  end

  defp canon_key(key, _kind), do: key

  defp signed_key?(type) when type in [:int32, :int64, :sint32, :sint64, :sfixed32, :sfixed64] do
    true
  end

  defp signed_key?(_type), do: false

  defp key_mask(:uint32), do: 0xFFFFFFFF
  defp key_mask(:fixed32), do: 0xFFFFFFFF
  defp key_mask(_type), do: 0xFFFFFFFFFFFFFFFF
end
