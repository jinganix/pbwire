defmodule Pbwire.Test.Defaults.Kind do
  @moduledoc false
  use Protobuf, enum: true, syntax: :proto2

  field(:UNSPEC, 0)
  field(:WORK, 1)
  field(:HOME, 2)
end

defmodule Pbwire.Test.Defaults.Holder do
  @moduledoc false
  # proto2 custom defaults on an enum and on a scalar: the suite pins the
  # decode of an absent enum to its default, like elixir-protobuf.
  use Protobuf, syntax: :proto2

  field(:name, 1, required: true, type: :string)
  field(:kind, 2, optional: true, type: Pbwire.Test.Defaults.Kind, enum: true, default: :WORK)
  field(:count, 3, optional: true, type: :int32, default: 42)
end

defmodule Pbwire.Test.Twins.A do
  @moduledoc false
  use Protobuf, syntax: :proto3

  field(:name, 1, type: :string)
end

defmodule Pbwire.Test.Twins.B do
  @moduledoc false
  # Same field keys as TwinA, different module: putting B where A belongs
  # must raise, not silently encode as A.
  use Protobuf, syntax: :proto3

  field(:name, 1, type: :string)
end

defmodule Pbwire.Test.Twins.Outer do
  @moduledoc false
  use Protobuf, syntax: :proto3

  field(:child, 1, type: Pbwire.Test.Twins.A)
end

defmodule Pbwire.Test.Defaults.AliasKind do
  @moduledoc false
  # allow_alias: A and B share number 1; encoding :B must work like the
  # oracle even though field_props keeps only :A per number.
  use Protobuf, enum: true, syntax: :proto3

  field(:UNSPEC, 0)
  field(:A, 1)
  field(:B, 1)
end

defmodule Pbwire.Test.Defaults.AliasHolder do
  @moduledoc false
  use Protobuf, syntax: :proto3

  field(:kind, 1, type: Pbwire.Test.Defaults.AliasKind, enum: true)
end

defmodule Pbwire.Test.Ext.Foo do
  @moduledoc false
  use Protobuf, syntax: :proto2

  extensions([{100, 101}])
  field(:name, 1, optional: true, type: :string)
end

defmodule Pbwire.Test.Ext.FooExt do
  @moduledoc false
  use Protobuf, syntax: :proto2

  extend(Pbwire.Test.Ext.Foo, :my_custom, 100, optional: true, type: :string)
end

defmodule Pbwire.Test.Defaults.ByBoolEntry do
  @moduledoc false
  use Protobuf, map: true, syntax: :proto3

  field(:key, 1, type: :bool)
  field(:value, 2, type: :int32)
end

defmodule Pbwire.Test.Defaults.ByKindEntry do
  @moduledoc false
  use Protobuf, map: true, syntax: :proto3

  field(:key, 1, type: :string)
  field(:value, 2, type: Pbwire.Test.Defaults.AliasKind, enum: true)
end

defmodule Pbwire.Test.Defaults.BoolMap do
  @moduledoc false
  # Bool-keyed and enum-valued maps: default keys/values (false, the zero
  # enum name) must omit like the oracle, nil keys must omit too.
  use Protobuf, syntax: :proto3

  field(:by_bool, 1, repeated: true, type: Pbwire.Test.Defaults.ByBoolEntry, map: true)
  field(:by_kind, 2, repeated: true, type: Pbwire.Test.Defaults.ByKindEntry, map: true)
end

defmodule Pbwire.Test.Defaults.Proto2MapEntry do
  @moduledoc false
  use Protobuf, map: true, syntax: :proto2

  field(:key, 1, type: :string)
  field(:value, 2, type: :int32)
end

defmodule Pbwire.Test.Defaults.Proto2Map do
  @moduledoc false
  # A proto2-syntax entry: present zero values stay on the wire, absent
  # ones decode to zeros. Pins that entry presence follows entry syntax.
  use Protobuf, syntax: :proto2

  field(:m, 1, repeated: true, type: Pbwire.Test.Defaults.Proto2MapEntry, map: true)
end

defmodule Pbwire.Test.EvilProps do
  @moduledoc false
  # Modules that export a malformed __message_props__/0: Schema.build must
  # report an error tuple, not crash with BadMapError/KeyError.
  defstruct []

  defmodule ReturnsInt do
    def __message_props__, do: 42
  end

  defmodule ReturnsEmptyMap do
    def __message_props__, do: %{}
  end
end
