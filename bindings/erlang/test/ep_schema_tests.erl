%% load_cache/1: the schema comes from a gpb module's introspection list, so it
%% has to accept that list as gpb emits it (every field kind, oneofs, map
%% fields, aliases, and the gpb 5 defs-format-3 shapes) and resolve the message
%% and enum references between the definitions.
-module(ep_schema_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("gpb/include/gpb.hrl").

-record(m1, {a}).

%% Every field kind and occurrence in one schema, with options that are
%% irrelevant for the wire type (`packed` on non-packable types) and a default
%% that is not a valid value for the type: load_cache/1 must not care.
load_cache_accepts_every_field_kind_test() ->
    ok = pbwire:load_cache([
        {{msg, m1}, [
            {field, int32, 1, 1, int32, optional, [packed, {default, ok}]},
            {field, int64, 2, 2, int64, optional, [packed, {default, ok}]},
            {field, uint32, 3, 3, uint32, optional, [packed, {default, ok}]},
            {field, uint64, 4, 4, uint64, optional, [packed, {default, ok}]},
            {field, sint32, 5, 5, sint32, optional, [packed, {default, ok}]},
            {field, sint64, 6, 6, sint64, optional, [packed, {default, ok}]},
            {field, fixed32, 7, 7, fixed32, optional, [packed, {default, ok}]},
            {field, fixed64, 8, 8, fixed64, optional, [packed, {default, ok}]},
            {field, sfixed32, 9, 9, sfixed32, optional, [packed, {default, ok}]},
            {field, sfixed64, 10, 10, sfixed64, optional, [packed, {default, ok}]},
            {field, bool, 11, 11, bool, optional, [packed, {default, ok}]},
            {field, float, 12, 12, float, optional, [packed, {default, ok}]},
            {field, double, 13, 13, double, optional, [packed, {default, ok}]},
            {field, string, 14, 14, string, optional, [packed, {default, ok}]},
            {field, bytes, 15, 15, bytes, optional, [packed, {default, ok}]},
            {field, enum, 16, 16, {enum, e}, optional, [packed, {default, ok}]},
            {field, msg, 17, 17, {msg, m2}, optional, [packed, {default, ok}]},
            {field, map, 18, 18, {map, string, fixed32}, optional, [packed, {default, ok}]},
            {field, required, 19, 19, fixed32, required, [packed, {default, ok}]},
            {field, optional, 20, 20, fixed32, optional, [packed, {default, ok}]},
            {field, repeated, 21, 21, fixed32, repeated, [packed, {default, ok}]},
            {gpb_oneof, oneof, 22, [
                {field, int32, 22, 22, int32, optional, [packed, {default, ok}]},
                {field, int64, 23, 22, int64, optional, [packed, {default, ok}]}
            ]}
        ]},
        {{msg, m2}, [
            {field, int32, 0, 1, int32, optional, [packed, {default, ok}]}
        ]},
        {{msg, m3}, [
            {field, int32, 0, 1, int32, optional, [packed, {default, ok}]},
            {field, int64, 1, 2, int64, optional, [packed, {default, ok}]}
        ]},
        {{enum, e}, [
            {v1, 100},
            {v2, -2},
            {v3, -2},
            {option, allow_alias, true}
        ]}
    ]).

%% A oneof whose members are scalars, plus a plain field after it.
load_cache_oneof_test() ->
    ok = pbwire:load_cache([{{msg, 'Person'}, [
        #gpb_oneof{name = message_body, rnum = 2, fields = [
            #field{name = file_children, fnum = 3, rnum = 2, type = int32, occurrence = optional, opts = []},
            #field{name = xattr, fnum = 4, rnum = 2, type = bytes, occurrence = optional, opts = []}]},
        #field{name = proxy_session_id, fnum = 21, rnum = 3, type = bytes, occurrence = optional, opts = []}
    ]}]).

%% A oneof nested under a message, which is itself inside a oneof: the linker
%% has to resolve the whole tree before the first encode.
nested_oneof_roundtrip_test() ->
    Defs = [
        {{msg, 'ChildLink'}, [
            #field{name = name, fnum = 2, rnum = 2, type = bytes, occurrence = required, opts = []}
        ]},
        {{msg, 'FileChildren'}, [
            #field{name = child_links, fnum = 1, rnum = 2, type = {msg, 'ChildLink'}, occurrence = repeated, opts = []}
        ]},
        {{msg, 'FuseResponse'}, [
            #gpb_oneof{name = fuse_response, rnum = 2, fields = [
                #field{name = file_children, fnum = 3, rnum = 2, type = {msg, 'FileChildren'}, occurrence = optional, opts = []},
                #field{name = xattr, fnum = 13, rnum = 2, type = bytes, occurrence = optional, opts = []}
            ]}
        ]},
        {{msg, 'ServerMessage'}, [
            #gpb_oneof{name = message_body, rnum = 2, fields = [
                #field{name = fuse_response, fnum = 15, rnum = 2, type = {msg, 'FuseResponse'}, occurrence = optional, opts = []}
            ]}
        ]}
    ],
    ok = pbwire:load_cache(Defs),
    Msg = {'ServerMessage',
        {fuse_response,
            {'FuseResponse',
                {file_children,
                    {'FileChildren', [{'ChildLink', <<"1">>}]}
                }
            }
        }
    },
    Bin = pbwire:encode(Msg),
    Msg = pbwire:decode(Bin, 'ServerMessage').

%% A map inside a oneof (gpb rejects that in .proto, but hand-built defs can
%% still load): the synthesized entry node is owned by the member field, so
%% purge/replace must free it exactly once (it used to leak per load).
%% Cycling load + purge pins that freeing path.
oneof_map_member_load_purge_cycle_test() ->
    Defs = [{{msg, m1}, [
        #gpb_oneof{name = body, rnum = 2, fields = [
            #field{name = counts, fnum = 1, rnum = 2, type = {map, string, int32}, occurrence = optional, opts = []},
            #field{name = total, fnum = 2, rnum = 2, type = int32, occurrence = optional, opts = []}]}
    ]}],
    lists:foreach(
        fun(_) ->
            ok = pbwire:load_cache(Defs),
            ok = pbwire:purge_cache()
        end,
        lists:seq(1, 50)
    ).

%% A oneof member must name the oneof's own record slot, like every
%% gpb-generated def: the decoder writes values at member rnum into the
%% parent spot array, so a stray rnum (or 0) is an out-of-bounds write
%% waiting for its first decode. load_cache/1 rejects both shapes.
load_cache_rejects_oneof_member_rnum_mismatch_test() ->
    Bad9999 = [{{msg, m1}, [#gpb_oneof{name = o, rnum = 2, fields = [
        #field{name = a, fnum = 1, rnum = 9999, type = int32, occurrence = optional, opts = []}]}]}],
    ?assertError(_, pbwire:load_cache(Bad9999)),
    Bad0 = [{{msg, m1}, [#gpb_oneof{name = o, rnum = 2, fields = [
        #field{name = a, fnum = 1, rnum = 0, type = int32, occurrence = optional, opts = []}]}]}],
    ?assertError(_, pbwire:load_cache(Bad0)),
    BadOther = [{{msg, m1}, [
        #field{name = b, fnum = 2, rnum = 3, type = int32, occurrence = optional, opts = []},
        #gpb_oneof{name = o, rnum = 2, fields = [
            #field{name = a, fnum = 1, rnum = 3, type = int32, occurrence = optional, opts = []}]}]}],
    ?assertError(_, pbwire:load_cache(BadOther)).

%% Nested map types are term-nested in the defs, unlike msg references.
%% A moderately deep chain (40) must load and round-trip promptly (the
%% prelink walk used to re-enter every nested map level twice, which is
%% exponential), and a chain past the depth budget (2000) must be
%% rejected at load time instead of recursing off the C stack in the
%% parser/freer.
nested_map_type(0) -> int32;
nested_map_type(N) -> {map, string, nested_map_type(N - 1)}.

nested_map_val(0) -> 7;
nested_map_val(N) -> [{"k", nested_map_val(N - 1)}].

load_cache_nested_map_depth_test() ->
    Defs40 = [{{msg, m1}, [
        #field{name = f, fnum = 1, rnum = 2, type = nested_map_type(40),
               occurrence = repeated, opts = []}]}],
    ok = ep_test_helpers:load_cache(Defs40),
    Msg = {m1, [{"k", nested_map_val(39)}]},
    Bin = pbwire:encode(Msg),
    Msg = pbwire:decode(Bin, m1),
    TooDeep = lists:foldl(fun(_, Acc) -> {map, string, Acc} end, int32, lists:seq(1, 2000)),
    DefsDeep = [{{msg, m1}, [
        #field{name = f, fnum = 1, rnum = 2, type = TooDeep,
               occurrence = repeated, opts = []}]}],
    ?assertError(_, pbwire:load_cache(DefsDeep)).

%% A valueless enum (empty list, or only an allow_alias option) has no
%% fields array; decoding a required enum field would dereference NULL
%% for its zero default. load_cache/1 rejects both shapes.
load_cache_rejects_empty_enum_test() ->
    Msg = {{msg, m1}, [
        #field{name = a, fnum = 1, rnum = 2, type = {enum, e}, occurrence = required, opts = []}]},
    ?assertError(_, pbwire:load_cache([Msg, {{enum, e}, []}])),
    ?assertError(_, pbwire:load_cache([Msg, {{enum, e}, [{option, allow_alias, true}]}])),
    ok = pbwire:load_cache([Msg, {{enum, e}, [{v0, 0}]}]),
    {m1, v0} = pbwire:decode(<<>>, m1).

%% gpb 5 (defs format 3) emits enum values as {Sym, Value, Options} and keeps
%% the proto3 markers only in get_proto_defs/0, next to metadata entries such
%% as {proto_defs_version, 4} and {file, _}. load_cache/1 accepts that list
%% as-is; gpb has already verified the proto, so repeated values are aliases.
defs_format_3_enum_test() ->
    Defs = [{proto_defs_version, 4},
        {file, {"m", "m.proto"}},
        {syntax, "proto3"},
        {package, pkg},
        {{enum, e}, [{v1, 100, []},
            {v2, 100, []},
            {v3, 150, []}]},
        {{msg, m1}, [#?gpb_field{name = a, fnum = 1, rnum = #m1.a,
            type = {enum, e}, occurrence = defaulty,
            opts = []}]}],
    ok = pbwire:load_cache(Defs),
    #m1{a = v1} = pbwire:decode(<<8, 100>>, m1),
    #m1{a = v3} = pbwire:decode(<<8, 150, 1>>, m1),
    <<8, 100>> = pbwire:encode(#m1{a = v1}),
    <<8, 100>> = pbwire:encode(#m1{a = v2}).
