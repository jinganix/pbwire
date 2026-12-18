defmodule PbwireTest do
  @moduledoc """
  Self-check: every encode must be byte-identical to `Protobuf.encode/1`
  and every decode must equal `Protobuf.decode/2` on the same bytes.
  `elixir-protobuf` is the oracle, the way gpb is the oracle for the
  Erlang binding's suite.
  """
  use ExUnit.Case, async: false

  alias Pbwire.Test.Addressbook.{Person, PhoneNumber, PhoneType}
  alias Pbwire.Test.{Doc, DocKind, Scalars}
  alias Pbwire.Test.Defaults.BoolMap
  alias Pbwire.Test.Defaults.Holder
  alias Pbwire.Test.Nested.Doc, as: NestedDoc
  alias Pbwire.Test.Twins.{A, B, Outer}

  @mods [
    Person,
    PhoneNumber,
    PhoneType,
    Scalars,
    Doc,
    DocKind,
    NestedDoc,
    Holder,
    BoolMap,
    Pbwire.Test.Defaults.Proto2Map,
    Pbwire.Test.Defaults.Kind,
    Pbwire.Test.Defaults.AliasHolder,
    Pbwire.Test.Defaults.AliasKind,
    Pbwire.Test.Ext.Foo,
    A,
    B,
    Outer
  ]

  setup do
    :ok = Pbwire.load_schema(@mods)
    :ok
  end

  # -- loading ---------------------------------------------------------

  test "load_schema rejects non-protobuf modules" do
    assert_raise ArgumentError, ~r/not an elixir-protobuf/, fn ->
      Pbwire.load_schema([Enum])
    end
  end

  test "encode without a schema raises" do
    Pbwire.purge_schema()

    assert_raise ArgumentError, ~r/no schema loaded/, fn ->
      Pbwire.encode(%Person{name: "a", id: 1})
    end
  after
    Pbwire.load_schema(@mods)
  end

  test "decode of an unknown message raises" do
    assert_raise ArgumentError, ~r/no schema loaded/, fn ->
      Pbwire.decode(<<>>, NotLoaded)
    end
  end

  # -- proto2 addressbook ----------------------------------------------

  test "addressbook round trip, byte-identical to elixir-protobuf" do
    msg = %Person{
      name: "alice",
      id: 1234,
      email: "a@example.com",
      phones: [%PhoneNumber{number: "555-1234", type: :MOBILE}],
      nickname: "ally"
    }

    bin = Pbwire.encode(msg)
    assert bin == Protobuf.encode(msg)
    assert Pbwire.decode(bin, Person) == msg
    assert Pbwire.decode(bin, Person) == Protobuf.decode(bin, Person)
  end

  test "proto2 unset optional decodes to nil, custom default applies" do
    msg = %Person{name: "bob", id: 7}
    bin = Pbwire.encode(msg)
    assert bin == Protobuf.encode(msg)

    decoded = Pbwire.decode(bin, Person)
    assert decoded.email == nil
    assert decoded.phones == []
    # elixir-protobuf applies [default = "anon"] on decode; so do we.
    assert decoded.nickname == Protobuf.decode(bin, Person).nickname
  end

  test "proto2 required fields are enforced" do
    assert_raise ErlangError, fn ->
      Pbwire.encode(%Person{name: "no-id"})
    end

    assert_raise ErlangError, fn ->
      Pbwire.encode(%Person{name: "x", id: :undefined})
    end
  end

  test "absent required fields decode to nil like the oracle, present zeros stay zero" do
    assert Pbwire.decode(<<>>, Person) == Protobuf.decode(<<>>, Person)
    assert Pbwire.decode(<<16, 1>>, Person).name == nil
    assert Pbwire.decode(<<10, 0, 16, 0>>, Person) == %Person{name: "", id: 0}
  end

  test "proto2 custom defaults apply to absent enum and scalar fields" do
    msg = %Holder{name: "x"}
    bin = Pbwire.encode(msg)
    assert bin == Protobuf.encode(msg)
    assert Pbwire.decode(bin, Holder) == msg
    assert Pbwire.decode(<<>>, Holder) == Protobuf.decode(<<>>, Holder)
    assert Pbwire.decode(<<>>, Holder).kind == :WORK
  end

  test "nil map values encode as absent values, byte-identical to the oracle" do
    assert Pbwire.encode(%Doc{attrs: %{"k" => nil}}) ==
             Protobuf.encode(%Doc{attrs: %{"k" => nil}})

    assert Pbwire.encode(%Doc{counts: %{1 => nil}}) ==
             Protobuf.encode(%Doc{counts: %{1 => nil}})

    scalar_nil = Protobuf.encode(%Doc{attrs: %{"k" => nil}})
    assert Pbwire.decode(scalar_nil, Doc) == Protobuf.decode(scalar_nil, Doc)

    nested_nil = %NestedDoc{nested: %{"a" => nil}}
    assert Pbwire.encode(nested_nil) == Protobuf.encode(nested_nil)

    assert Pbwire.decode(Protobuf.encode(nested_nil), NestedDoc) ==
             %NestedDoc{nested: %{"a" => %{}}}

    # A nil message map value is a key-only entry; the oracle reads it
    # back as nil, and so does Pbwire.
    msg_nil = %Doc{counts: %{1 => nil}}
    assert Pbwire.decode(Protobuf.encode(msg_nil), Doc).counts == %{1 => nil}
  end

  test "default-valued and nil map keys/values omit like the oracle" do
    for msg <- [
          %Doc{attrs: %{"k" => 0}, counts: %{0 => %Doc{title: "t"}}},
          %Doc{attrs: %{nil => 1}},
          %NestedDoc{nested: %{"a" => %{"x" => 0}}},
          %BoolMap{by_bool: %{false => 4, true => 3}, by_kind: %{"k" => :UNSPEC}},
          %BoolMap{by_bool: %{nil => 3}, by_kind: %{"k" => nil}},
          %Pbwire.Test.Defaults.Proto2Map{m: %{"k" => 0}},
          %Pbwire.Test.Defaults.Proto2Map{m: %{"k" => nil}},
          %Pbwire.Test.Defaults.Proto2Map{m: %{[] => 1}}
        ] do
      bin = Pbwire.encode(msg)
      assert bin == Protobuf.encode(msg), "encode #{inspect(msg)}"
      assert Pbwire.decode(bin, msg.__struct__) == Protobuf.decode(bin, msg.__struct__)
    end
  end

  test "nil oneof member encodes as unset, nil repeated message elements are skipped" do
    for choice <- [{:pick_a, nil}, {:pick_b, nil}, {:pick_m, nil}] do
      msg = %Doc{choice: choice}
      assert Pbwire.encode(msg) == Protobuf.encode(msg), "choice #{inspect(choice)}"
      assert Pbwire.encode(msg) == <<>>
    end

    msg = %Person{name: "a", id: 1, phones: [nil, %PhoneNumber{number: "x"}]}
    assert Pbwire.encode(msg) == Protobuf.encode(msg)
    assert Pbwire.encode(%Person{name: "a", id: 1, phones: nil}) == <<10, 1, 97, 16, 1>>
  end

  test "wrong-typed nested struct values raise ArgumentError" do
    assert_raise ArgumentError, ~r/expected a Pbwire.Test.Twins.A struct/, fn ->
      Pbwire.encode(%Outer{child: %B{name: "x"}})
    end

    assert_raise ArgumentError, ~r/expected a Pbwire.Test.Addressbook.Person struct/, fn ->
      Pbwire.encode(%Doc{sub: %Scalars{f_int32: 1}})
    end

    assert_raise ArgumentError, ~r/expected a Pbwire.Test.Addressbook.Person struct/, fn ->
      Pbwire.encode(%Doc{sub: 5})
    end
  end

  test "malformed __message_props__ modules are ArgumentErrors, not crashes" do
    for mod <- [Pbwire.Test.EvilProps.ReturnsInt, Pbwire.Test.EvilProps.ReturnsEmptyMap] do
      assert {:error, _} = Pbwire.Schema.build([mod])

      assert_raise ArgumentError, ~r/not an elixir-protobuf/, fn ->
        Pbwire.load_schema([mod])
      end
    end
  end

  test "an empty schema is an ArgumentError" do
    assert_raise ArgumentError, ~r/no loadable/, fn -> Pbwire.load_schema([]) end
  end

  test "unknown load_schema options raise instead of being dropped" do
    assert_raise ArgumentError, ~r/unknown option/, fn ->
      Pbwire.load_schema(@mods, max_byte: 1)
    end

    # The failed load leaves the previous schema in force.
    assert Pbwire.encode(%Doc{title: "t"}) == Protobuf.encode(%Doc{title: "t"})
  end

  test "enum aliases encode like the oracle and decode to the canonical name" do
    alias Pbwire.Test.Defaults.AliasHolder

    for value <- [:A, :B, :UNSPEC] do
      msg = %AliasHolder{kind: value}
      assert Pbwire.encode(msg) == Protobuf.encode(msg)
    end

    assert Pbwire.decode(<<8, 1>>, AliasHolder) == Protobuf.decode(<<8, 1>>, AliasHolder)
    assert Pbwire.decode(<<8, 1>>, AliasHolder).kind == :A
  end

  test "extensions and unknown fields on encode raise instead of being dropped" do
    foo =
      Pbwire.Test.Ext.Foo.put_extension(
        %Pbwire.Test.Ext.Foo{name: "x"},
        Pbwire.Test.Ext.FooExt,
        :my_custom,
        "Custom"
      )

    assert_raise ArgumentError, ~r/extensions are not supported/, fn ->
      Pbwire.encode(foo)
    end

    person = %Person{name: "a", id: 1}
    person = %{person | __unknown_fields__: [{99, 0, 1}]}

    assert_raise ArgumentError, ~r/unknown fields/, fn ->
      Pbwire.encode(person)
    end

    assert_raise ArgumentError, ~r/unknown fields/, fn ->
      Pbwire.encode(%Doc{sub: person})
    end

    # A Pbwire-decoded struct carries neither and encodes normally.
    decoded = Pbwire.decode(Protobuf.encode(%Person{name: "a", id: 1}), Person)
    assert Pbwire.encode(decoded) == Protobuf.encode(decoded)
  end

  test "enum modules are not message targets" do
    assert_raise ArgumentError, ~r/not a message/, fn ->
      Pbwire.decode(<<>>, PhoneType)
    end

    assert_raise ArgumentError, ~r/is an enum/, fn ->
      Pbwire.encode(%PhoneType{})
    end
  end

  # -- proto2 scalars ---------------------------------------------------

  test "every scalar type round trips, packed and unpacked" do
    msg = %Scalars{
      f_int32: -1,
      f_int64: -9_000_000_000,
      f_uint32: 4_000_000_000,
      f_uint64: 18_000_000_000_000_000_000,
      f_sint32: -2_000_000_000,
      f_sint64: -4_000_000_000_000_000_000,
      f_fixed32: 4_000_000_001,
      f_fixed64: 18_000_000_000_000_000_001,
      f_sfixed32: -2_000_000_001,
      f_sfixed64: -4_000_000_000_000_000_001,
      f_bool: true,
      f_float: 1.5,
      f_double: -1.25,
      f_string: "héllo",
      f_bytes: <<0, 255, 1>>,
      r_packed: [1, -2, 300],
      r_unpacked: [1, -2, 300]
    }

    bin = Pbwire.encode(msg)
    assert bin == Protobuf.encode(msg)
    assert Pbwire.decode(bin, Scalars) == Protobuf.decode(bin, Scalars)
  end

  test "float specials map between the two runtimes' atoms" do
    for special <- [:infinity, :negative_infinity] do
      msg = %Scalars{f_float: special, f_double: special}
      bin = Pbwire.encode(msg)
      assert bin == Protobuf.encode(msg)
      assert Pbwire.decode(bin, Scalars) == Protobuf.decode(bin, Scalars)
    end

    # NaN has several valid encodings (the NIF writes the quiet-NaN bits,
    # elixir-protobuf a signalling variant); both decode to :nan.
    msg = %Scalars{f_float: :nan, f_double: :nan}

    assert Pbwire.decode(Pbwire.encode(msg), Scalars) ==
             Protobuf.decode(Protobuf.encode(msg), Scalars)
  end

  # -- proto3 doc -------------------------------------------------------

  test "proto3 zero values are omitted, byte-identical" do
    msg = %Doc{}
    bin = Pbwire.encode(msg)
    assert bin == <<>>
    assert bin == Protobuf.encode(msg)
    assert Pbwire.decode(bin, Doc) == Protobuf.decode(bin, Doc)
  end

  test "proto3 full message round trip" do
    sub = %Person{name: "nested", id: 3, phones: [%PhoneNumber{number: "x"}]}

    msg = %Doc{
      title: "t",
      count: -42,
      flag: true,
      blob: <<1, 2, 3>>,
      score: 2.5,
      ratio: 0.5,
      kind: :B,
      sub: sub,
      labels: ["a", "b"],
      nums: [1, 2, 3],
      attrs: %{"k" => 1},
      counts: %{7 => %Doc{title: "inner"}},
      choice: {:pick_b, 9}
    }

    bin = Pbwire.encode(msg)
    assert bin == Protobuf.encode(msg)
    assert Pbwire.decode(bin, Doc) == Protobuf.decode(bin, Doc)
    assert Pbwire.decode(bin, Doc) == msg
  end

  test "nested maps round trip, byte-identical to elixir-protobuf" do
    msg = %NestedDoc{nested: %{"a" => %{"x" => 1, "y" => 2}, "b" => %{}}}

    bin = Pbwire.encode(msg)
    assert bin == Protobuf.encode(msg)
    assert Pbwire.decode(bin, NestedDoc) == Protobuf.decode(bin, NestedDoc)
    assert Pbwire.decode(bin, NestedDoc).nested == msg.nested
    assert Pbwire.encode(Pbwire.decode(bin, NestedDoc)) == bin
  end

  test "proto3 explicit optional keeps presence of zero" do
    msg = %Doc{comment: "", level: 0}
    bin = Pbwire.encode(msg)
    assert bin == Protobuf.encode(msg)
    assert byte_size(bin) > 0
    assert Pbwire.decode(bin, Doc) == msg
  end

  test "oneof members round trip, each member type" do
    for choice <- [nil, {:pick_a, "s"}, {:pick_b, -5}, {:pick_m, %Person{name: "n", id: 1}}] do
      msg = %Doc{title: "oneof", choice: choice}
      bin = Pbwire.encode(msg)
      assert bin == Protobuf.encode(msg), "choice #{inspect(choice)}"
      assert Pbwire.decode(bin, Doc) == Protobuf.decode(bin, Doc)
    end
  end

  test "unknown enum numbers decode to integers like the oracle" do
    # field 7 (kind), varint 99: unknown to DocKind.
    bin = <<56, 99>>
    assert Pbwire.decode(bin, Doc) == Protobuf.decode(bin, Doc)
    assert Pbwire.decode(bin, Doc).kind == 99
  end

  test "malformed wire data raises instead of returning garbage" do
    assert_raise ErlangError, fn -> Pbwire.decode(<<255, 255, 255>>, Doc) end
    assert_raise ErlangError, fn -> Pbwire.decode(<<10, 5, 1, 2>>, Doc) end
  end

  test "loading a second schema replaces the first" do
    :ok = Pbwire.load_schema([Scalars])

    assert_raise ArgumentError, ~r/no schema loaded/, fn ->
      Pbwire.encode(%Person{name: "a", id: 1})
    end

    msg = %Scalars{f_int32: 1}
    assert Pbwire.encode(msg) == Protobuf.encode(msg)
  after
    Pbwire.load_schema(@mods)
  end

  test "large repeated field round trip" do
    msg = %Doc{nums: Enum.to_list(1..3000), labels: List.duplicate("x", 100)}
    bin = Pbwire.encode(msg)
    assert bin == Protobuf.encode(msg)
    assert Pbwire.decode(bin, Doc) == msg
  end

  # -- convenience wrappers ---------------------------------------------

  test "encode_msg/decode_msg load the schema per call" do
    Pbwire.purge_schema()
    msg = %Person{name: "w", id: 9}
    bin = Pbwire.encode_msg(msg, @mods)
    assert bin == Protobuf.encode(msg)
    assert Pbwire.decode_msg(bin, Person, @mods) == msg
  after
    Pbwire.load_schema(@mods)
  end

  # -- schema defs (no NIF needed) --------------------------------------

  test "generated defs carry field numbers, presence and packing" do
    {:ok, {defs, _specs}} = Pbwire.Schema.build([Doc, DocKind])

    assert {:syntax, ~c"proto3"} in defs
    assert {:proto3_msgs, proto3} = List.keyfind(defs, :proto3_msgs, 0)
    assert Doc in proto3 and DocKind in proto3

    {{:msg, Doc}, fields} = List.keyfind(defs, {:msg, Doc}, 0)

    by_name =
      Map.new(fields, fn
        {:field, name, _, _, _, _, _} = f -> {name, f}
        {:gpb_oneof, name, _, _} = f -> {name, f}
      end)

    assert {:field, :title, 1, _, :string, :defaulty, []} = by_name[:title]
    assert {:field, :comment, 13, _, :string, :optional, []} = by_name[:comment]
    assert {:field, :nums, 10, _, :int32, :repeated, [:packed]} = by_name[:nums]
    assert {:field, :kind, 7, _, {:enum, DocKind}, :defaulty, []} = by_name[:kind]

    assert {:field, :attrs, 11, _, {:msg, Pbwire.Test.Doc.AttrsEntry}, :repeated, []} =
             by_name[:attrs]

    {:ok, {nested_defs, _}} = Pbwire.Schema.build([NestedDoc])
    {{:msg, NestedDoc}, [nested_field]} = List.keyfind(nested_defs, {:msg, NestedDoc}, 0)

    assert {:field, :nested, 1, _, {:msg, Pbwire.Test.Nested.OuterEntry}, :repeated, []} =
             nested_field

    assert {:gpb_oneof, :choice, _, members} = by_name[:choice]
    assert Enum.map(members, &elem(&1, 1)) == [:pick_a, :pick_b, :pick_m]
  end

  # -- delimited framing ------------------------------------------------

  test "delimited round trip, frame plus rest" do
    msg = %Person{name: "alice", id: 1}
    bin = Pbwire.encode(msg)
    frame = Pbwire.encode_delimited(msg)
    assert frame == <<byte_size(bin)>> <> bin
    assert Pbwire.decode_delimited(frame, Person) == {Pbwire.decode(bin, Person), <<>>}
  end

  test "delimited concatenated frames decode in turn" do
    m1 = %Person{name: "a", id: 1}
    m2 = %Person{name: "b", id: 2, email: "x@y"}
    stream = Pbwire.encode_delimited(m1) <> Pbwire.encode_delimited(m2)
    assert {^m1, rest} = Pbwire.decode_delimited(stream, Person)
    assert Pbwire.decode_delimited(rest, Person) == {m2, <<>>}
  end

  test "delimited truncated input raises" do
    assert_raise ErlangError, fn -> Pbwire.decode_delimited(<<5, 1, 2>>, Person) end
    assert_raise ErlangError, fn -> Pbwire.decode_delimited(<<>>, Person) end
  end

  # -- deterministic encoding -------------------------------------------

  test "deterministic map order is insertion-independent" do
    a = %Doc{title: "det", attrs: %{"b" => 2, "a" => 1}, counts: %{3 => %Doc{}, 1 => %Doc{}}}
    b = %Doc{title: "det", attrs: %{"a" => 1, "b" => 2}, counts: %{1 => %Doc{}, 3 => %Doc{}}}
    assert Pbwire.encode_deterministic(a) == Pbwire.encode_deterministic(b)

    assert Pbwire.decode(Pbwire.encode_deterministic(a), Doc) ==
             Protobuf.decode(Protobuf.encode(a), Doc)
  end

  test "deterministic keeps repeated order and matches the oracle without maps" do
    msg = %Doc{title: "t", nums: [3, 1, 2], labels: ["b", "a"]}
    assert Pbwire.encode_deterministic(msg) == Protobuf.encode(msg)
    assert Pbwire.decode(Pbwire.encode_deterministic(msg), Doc) == msg
  end

  # -- limits ------------------------------------------------------------

  test "max_bytes rejects oversized inputs" do
    msg = %Person{name: "alice", id: 1}
    bin = Pbwire.encode(msg)
    size = byte_size(bin)

    :ok = Pbwire.load_schema(@mods, max_bytes: size - 1)
    assert_raise ErlangError, fn -> Pbwire.decode(bin, Person) end

    :ok = Pbwire.load_schema(@mods, max_bytes: size)
    assert Pbwire.decode(bin, Person) == msg
  after
    Pbwire.load_schema(@mods, max_bytes: 0)
  end

  test "max_depth rejects deep nesting" do
    deep =
      Enum.reduce(1..8, %Doc{}, fn _, acc -> %Doc{counts: %{1 => acc}} end)

    bin = Pbwire.encode(deep)
    assert Pbwire.decode(bin, Doc) == deep

    :ok = Pbwire.load_schema(@mods, max_depth: 3)
    assert_raise ErlangError, fn -> Pbwire.decode(bin, Doc) end
  after
    Pbwire.load_schema(@mods, max_depth: 0)
  end

  # Threading proof: 8 streams x 200 iters x three phases, mirroring the
  # other bindings' shape over the matrix3 oracle (test/gen/matrix3.ex):
  #
  #   (a) independent-struct encode == want bytes,
  #   (b) SHARED read-only struct concurrent encode == want bytes,
  #   (c) fresh-target decode of want with field checks (NOT re-encode).
  #
  # Processes share nothing mutable: the schema is loaded once up front
  # (specs in :persistent_term, the NIF cache read-locked per the Erlang
  # binding's guarantee), each encode builds a fresh tuple and returns fresh
  # binaries, and Elixir structs are immutable values. BEAM processes have
  # separate heaps, so per-worker ownership holds by construction. Timing
  # prints only, never asserted; failures name worker+phase.
  test "concurrent encode/decode over the matrix3 oracle" do
    alias Structtest.{Inner3, Scalars3}
    alias Structtest.Matrix3.Registry

    :ok = Pbwire.load_schema(Registry.message_modules())
    reference = File.read!(Path.join([__DIR__, "..", "..", "c", "tests", "data", "matrix3.bin"]))

    build = fn ->
      %Scalars3{
        i32: -2_147_483_648,
        i64: 9_223_372_036_854_775_807,
        u32: 4_294_967_295,
        u64: 18_446_744_073_709_551_615,
        s32: -2_147_483_648,
        s64: -9_223_372_036_854_775_808,
        fx32: 0xDEADBEEF,
        fx64: 72_623_859_790_382_856,
        sfx32: -2_147_483_648,
        sfx64: -9_223_372_036_854_775_808,
        f32: :infinity,
        f64: -123_456.789,
        flag: true,
        str: "hello",
        color: :COLOR3_GREEN,
        inner: %Inner3{name: "kid", value: 42},
        nums: [1, -5, 300],
        tags: ["a", "bb"],
        inners: [%Inner3{name: "x", value: 1}, %Inner3{name: "y", value: -2}],
        opt_i32: -7,
        opt_str: "opt",
        flags: [true, false, true]
      }
    end

    # Serial oracle pin: one encode must equal the protoc bytes before any
    # stream starts, so a mapping bug fails here and not in a worker.
    want = Pbwire.encode(build.())
    assert want == reference
    assert want == Protobuf.encode(build.())

    shared = build.()
    total = 8 * 200 * 3
    t0 = System.monotonic_time(:millisecond)

    problems =
      1..8
      |> Task.async_stream(
        fn worker ->
          Enum.flat_map(1..200, fn _ ->
            a =
              if Pbwire.encode(build.()) == want,
                do: [],
                else: ["phase (a) independent-encode != want bytes"]

            b =
              if Pbwire.encode(shared) == want,
                do: [],
                else: ["phase (b) shared-read-only-encode != want bytes"]

            c =
              try do
                back = Pbwire.decode(want, Scalars3)

                if back == Protobuf.decode(want, Scalars3) and back.i32 == -2_147_483_648 and
                     back.u64 == 18_446_744_073_709_551_615 and back.f32 == :infinity and
                     back.f64 == -123_456.789 and back.flag == true and back.str == "hello" and
                     back.color == :COLOR3_GREEN and back.inner == %Inner3{name: "kid", value: 42} and
                     back.nums == [1, -5, 300] and back.tags == ["a", "bb"] and
                     length(back.inners) == 2 and back.opt_i32 == -7 and
                     back.opt_str == "opt" and back.flags == [true, false, true] do
                  []
                else
                  ["phase (c) fresh-target decode field mismatch"]
                end
              rescue
                e -> ["phase (c) fresh-target decode raised #{inspect(e)}"]
              end

            Enum.map(a ++ b ++ c, &"worker #{worker}: #{&1}")
          end)
        end,
        max_concurrency: 8,
        timeout: :infinity
      )
      |> Enum.flat_map(fn
        {:ok, ps} -> ps
        {:exit, reason} -> ["stream exited: #{inspect(reason)}"]
      end)

    elapsed = System.monotonic_time(:millisecond) - t0
    IO.puts("concurrent: #{total} encodes+decodes in #{Float.round(elapsed / 1000, 3)} s")

    assert problems == [],
           "concurrent failures: " <> Enum.join(Enum.take(problems, 8), "; ")
  after
    Pbwire.load_schema(@mods)
  end
end
