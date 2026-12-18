%% Wire-format edge cases exercised through the real NIF: malformed tags,
%% groups on non-group fields, reserved wire types and group nesting depth.
%% These back the hardening in ep_decoder.c; the C stub tests cover the same
%% paths without the Erlang API in front of them.
-module(ep_wire_edge_case_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("gpb/include/gpb.hrl").

-define(GROUP_DEPTH_LIMIT, 100).

optional_int32_defs() ->
    [{{msg, m1}, [
        #field{name = a, fnum = 1, rnum = 2, type = int32, occurrence = optional, opts = []}
    ]}].

unknown_defs() ->
    [{{msg, m1}, [
        #field{name = a, fnum = 1, rnum = 2, type = int32, occurrence = optional, opts = []},
        #field{name = '$unknown', fnum = undefined, rnum = 3, type = unknown, occurrence = repeated, opts = []}
    ]}].

two_int32_defs() ->
    [{{msg, m1}, [
        #field{name = a, fnum = 1, rnum = 2, type = int32, occurrence = optional, opts = []},
        #field{name = b, fnum = 2, rnum = 3, type = int32, occurrence = optional, opts = []}
    ]}].

bytes_defs() ->
    [{{msg, m1}, [
        #field{name = a, fnum = 1, rnum = 2, type = bytes, occurrence = optional, opts = []}
    ]}].

nested_defs() ->
    [{{msg, m1}, [
        #field{name = a, fnum = 1, rnum = 2, type = {msg, m2}, occurrence = optional, opts = []}
    ]},
     {{msg, m2}, [
        #field{name = b, fnum = 1, rnum = 2, type = int32, occurrence = optional, opts = []}
    ]}].

packed_defs() ->
    [{{msg, m1}, [
        %% gpb carries packed as a bare atom opt, not a {packed, true} tuple;
        %% the tuple shape is rejected at load time and would mask the
        %% decode assertions below behind a load error.
        #field{name = a, fnum = 1, rnum = 2, type = int32, occurrence = repeated, opts = [packed]}
    ]}].

start_group(N) ->
    <<((N bsl 3) bor 3)>>.

end_group(N) ->
    <<((N bsl 3) bor 4)>>.

nested_groups(Depth) ->
    iolist_to_binary([binary:copy(start_group(1), Depth), binary:copy(end_group(1), Depth)]).

decode(Defs, Bin) ->
    ok = ep_test_helpers:load_cache(Defs),
    pbwire:decode(Bin, m1).

%% A group where a scalar is expected is skipped, the field keeps its default.
group_wire_type_on_scalar_field_is_skipped_test() ->
    %% start group 1, field 1 varint = 1, end group 1
    ?assertEqual({m1, undefined}, decode(optional_int32_defs(), <<16#0b, 16#08, 16#01, 16#0c>>)).

nested_group_on_scalar_field_is_skipped_test() ->
    %% start group 1, start+end group 2, end group 1
    ?assertEqual({m1, undefined}, decode(optional_int32_defs(), <<16#0b, 16#13, 16#14, 16#0c>>)).

unterminated_group_raises_test() ->
    ok = ep_test_helpers:load_cache(optional_int32_defs()),
    ?assertError(_, pbwire:decode(<<16#0b, 16#08, 16#01>>, m1)).

group_nesting_at_limit_decodes_test() ->
    ?assertEqual({m1, undefined}, decode(optional_int32_defs(), nested_groups(?GROUP_DEPTH_LIMIT))).

group_nesting_over_limit_raises_instead_of_crashing_test() ->
    ok = ep_test_helpers:load_cache(optional_int32_defs()),
    ?assertError(_, pbwire:decode(nested_groups(?GROUP_DEPTH_LIMIT + 1), m1)),
    %% unclosed deep nesting must fail too, not overflow the C stack
    ?assertError(_, pbwire:decode(binary:copy(start_group(1), 40000), m1)).

field_number_over_32_bits_raises_test() ->
    ok = ep_test_helpers:load_cache(optional_int32_defs()),
    %% field number 2^32, wire type 0
    ?assertError(_, pbwire:decode(<<16#80, 16#80, 16#80, 16#80, 16#80, 16#01, 16#01>>, m1)).

reserved_wire_types_raise_test() ->
    ok = ep_test_helpers:load_cache(optional_int32_defs()),
    ?assertError(_, pbwire:decode(<<16#0e>>, m1)), % field 1, wire type 6
    ?assertError(_, pbwire:decode(<<16#0f>>, m1)). % field 1, wire type 7

end_group_at_top_level_raises_test() ->
    ok = ep_test_helpers:load_cache(optional_int32_defs()),
    ?assertError(_, pbwire:decode(<<16#0c>>, m1)).

%% {default, V} is accepted in field options but never applied: epb leaves a
%% missing optional undefined (like gpb without defaults-for-omitted), and on
%% encode follows presence, not the declared default.
default_field_option_is_never_applied_test() ->
    Defs = [{{msg, m1}, [
        #field{name = a, fnum = 1, rnum = 2, type = int32, occurrence = optional,
            opts = [{default, 42}]}
    ]}],
    ?assertEqual({m1, undefined}, decode(Defs, <<>>)),
    ?assertEqual({m1, 3}, decode(Defs, <<16#08, 16#03>>)),
    ok = ep_test_helpers:load_cache(Defs),
    ?assertEqual(<<>>, pbwire:encode({m1, undefined})),
    ?assertEqual(<<8, 42>>, pbwire:encode({m1, 42})),
    ?assertEqual(gpb:encode_msg({m1, 42}, Defs), pbwire:encode({m1, 42})),
    ?assertEqual({m1, 42}, pbwire:decode(<<8, 42>>, m1)).

unknown_group_is_collected_test() ->
    %% start group 2, field 1 varint = 5, end group 2
    Bin = <<16#13, 16#08, 16#05, 16#14>>,
    ?assertEqual({m1, undefined, [{group, 2, [{varint, 1, 5}]}]}, decode(unknown_defs(), Bin)).

unknown_deep_group_nesting_over_limit_raises_test() ->
    ok = ep_test_helpers:load_cache(unknown_defs()),
    Deep = binary:copy(start_group(2), ?GROUP_DEPTH_LIMIT + 1),
    ?assertError(_, pbwire:decode(Deep, m1)).

%% A tag is a varint32: it is read in at most five bytes and bits above bit 31
%% are dropped before the field number is derived. Length prefixes are a strict
%% varint32 instead: overflow and a sixth byte are rejected. Both rules match
%% the reference parsers (the same behaviour pbwire's conformance run pins).

tag_truncates_to_32_bits_test() ->
    %% Fifth byte 0x70 sets bit 34; it is dropped, so this is field 2's tag and
    %% 0x01 is that field's value.
    ?assertEqual(
        {m1, undefined, 1},
        decode(two_int32_defs(), <<16#90, 16#80, 16#80, 16#80, 16#70, 16#01>>)).

tag_wider_than_32_bits_raises_test() ->
    %% A sixth byte means the tag is not a varint32, even when it adds nothing.
    ?assertError(
        _,
        decode(
            optional_int32_defs(),
            <<16#88, 16#80, 16#80, 16#80, 16#80, 16#00, 16#01>>
        )).

tag_high_bits_become_an_unknown_field_test() ->
    %% Four bits in the fifth byte still fit in 32 bits: a valid tag for an
    %% undeclared field, so it is skipped.
    ?assertEqual(
        {m1, undefined, undefined},
        decode(two_int32_defs(), <<16#90, 16#80, 16#80, 16#80, 16#0f, 16#01>>)).

tag_non_minimal_bytes_are_accepted_test() ->
    ?assertEqual(
        {m1, undefined, 1},
        decode(two_int32_defs(), <<16#90, 16#80, 16#80, 16#80, 16#00, 16#01>>)).

length_prefix_wider_than_32_bits_raises_test() ->
    %% Unlike a tag, a fifth byte above 0x0f is rejected, not truncated.
    ?assertError(
        _, decode(bytes_defs(), <<16#0a, 16#80, 16#80, 16#80, 16#80, 16#70>>)
    ).

length_prefix_six_bytes_raises_test() ->
    ?assertError(
        _, decode(bytes_defs(), <<16#0a, 16#80, 16#80, 16#80, 16#80, 16#80, 16#00>>)
    ).

length_prefix_ten_bytes_raises_test() ->
    ?assertError(
        _,
        decode(
            bytes_defs(),
            <<16#0a, 16#80, 16#80, 16#80, 16#80, 16#80, 16#80, 16#80, 16#80, 16#80, 16#00>>
        )).

length_prefix_non_minimal_bytes_decode_test() ->
    %% 0x81 80 80 80 00 is five bytes that encode length 1: in range, accepted.
    ?assertEqual(
        {m1, <<"x">>},
        decode(bytes_defs(), <<16#0a, 16#81, 16#80, 16#80, 16#80, 16#00, $x>>)
    ).

unknown_length_prefix_wider_than_32_bits_raises_test() ->
    %% The same rule while skipping an undeclared length-delimited field.
    ?assertError(
        _, decode(optional_int32_defs(), <<16#1a, 16#80, 16#80, 16#80, 16#80, 16#70>>)
    ).

nested_length_prefix_wider_than_32_bits_raises_test() ->
    ?assertError(
        _, decode(nested_defs(), <<16#0a, 16#80, 16#80, 16#80, 16#80, 16#70>>)
    ).

packed_length_prefix_wider_than_32_bits_raises_test() ->
    ?assertError(
        _, decode(packed_defs(), <<16#0a, 16#80, 16#80, 16#80, 16#80, 16#70>>)
    ).

group_length_prefix_wider_than_32_bits_raises_test() ->
    %% Unknown group 3 holding a length-delimited field with an overflowing prefix.
    ?assertError(
        _,
        decode(
            optional_int32_defs(),
            <<16#1b, 16#0a, 16#80, 16#80, 16#80, 16#80, 16#70, 16#1c>>
        )
    ).

group_field_number_zero_raises_test() ->
    %% Field number 0 is invalid inside a skipped group too.
    ?assertError(_, decode(optional_int32_defs(), <<16#1b, 16#00, 16#1c>>)).

%% -- top-level node kind, packed bounds, depth caps, encoder recursion ----

%% decode/encode name a message, not an enum: enum nodes store
%% ep_enum_field_t fields, so walking one as a message reads out of bounds.
enum_name_at_top_level_raises_test() ->
    Defs = [{{msg, m1}, []}, {{enum, e}, [{v1, 100}, {v2, -2}, {v3, 3}]}],
    ok = ep_test_helpers:load_cache(Defs),
    ?assertError(e, pbwire:decode(<<>>, e)),
    ?assertError(e, pbwire:encode({e, 1, 2, 3})).

%% A packed element that runs past its length prefix is truncated data,
%% even when the bytes after the payload would complete the varint.
packed_element_past_payload_end_raises_test() ->
    ?assertError(_, decode(packed_defs(), <<10, 1, 128, 1>>)),
    ?assertError(_, decode(packed_defs(), <<10, 2, 128, 128, 1>>)),
    %% ... and a well-formed packed payload still decodes.
    ?assertEqual({m1, [1, 2]}, decode(packed_defs(), <<10, 2, 1, 2>>)).

repeated_defs() ->
    [{{msg, m1}, [
        #field{name = a, fnum = 1, rnum = 2, type = {msg, m1}, occurrence = repeated, opts = []},
        #field{name = v, fnum = 2, rnum = 3, type = int32, occurrence = optional, opts = []}
    ]}].

len_varint(N) when N < 128 -> <<N>>;
len_varint(N) -> <<(128 bor (N band 127)), (len_varint(N bsr 7))/binary>>.

nested_repeated_wire(Depth) ->
    lists:foldl(
        fun(_, Acc) ->
            Len = byte_size(Acc),
            <<10, (len_varint(Len))/binary, Acc/binary>>
        end,
        <<16, 7>>,
        lists:seq(1, Depth)
    ).

%% Repeated (and map) nesting takes the same spot-stack cap as singular
%% nesting; without it a hostile payload grows the retained per-scheduler
%% stack without bound. 400 levels (the pinned deep case) still decode.
repeated_nesting_over_limit_raises_test() ->
    ok = ep_test_helpers:load_cache(repeated_defs()),
    ?assertMatch({m1, [_ | _], undefined}, pbwire:decode(nested_repeated_wire(400), m1)),
    ?assertError(_, pbwire:decode(nested_repeated_wire(1100), m1)).

%% Unknown-group items recurse in the encoder; the decoder never collects
%% groups deeper than the group cap, so hand-built deeper terms raise
%% instead of overflowing the scheduler stack.
encode_unknown_group_over_limit_raises_test() ->
    ok = ep_test_helpers:load_cache(unknown_defs()),
    Deep = lists:foldl(fun(_, Acc) -> {group, 1, [Acc]} end, {varint, 1, 5}, lists:seq(1, 200)),
    ?assertError(_, pbwire:encode({m1, undefined, [Deep]})).

%% The with_utf8 string path recurses over nested iolists; cap it the same
%% way instead of following attacker-built nesting off the C stack.
encode_deep_nested_string_raises_test() ->
    Defs = [{{msg, m1}, [
        #field{name = s, fnum = 1, rnum = 2, type = string, occurrence = optional, opts = []}
    ]}],
    ok = ep_test_helpers:load_cache(Defs),
    Deep = lists:foldl(fun(_, Acc) -> [Acc] end, [8364], lists:seq(1, 2000)),
    ?assertError(_, pbwire:encode({m1, Deep})).
