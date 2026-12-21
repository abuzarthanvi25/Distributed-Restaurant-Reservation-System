-module(gw_waitlist_tests).
-include_lib("eunit/include/eunit.hrl").

command() -> #{<<"request_id">> => <<"w1">>, <<"actor_id">> => 1,
               <<"restaurant_id">> => 2, <<"operation">> => <<"waitlist_join">>,
               <<"slot_id">> => 3, <<"guests">> => 4}.

valid_join_test() ->
    Result = #{<<"code">> => <<"WAITLIST_JOINED">>, <<"entry_id">> => 17},
    F = fun(C) -> ?assertEqual(command(), C), {ok, Result} end,
    ?assertEqual({reply, Result#{<<"request_id">> => <<"w1">>}}, gw_waitlist:handle(command(), F)).

validation_test() ->
    Never = fun(_) -> error(should_not_call_sql) end,
    C = command(),
    lists:foreach(fun(Bad) ->
        {reply, Reply} = gw_waitlist:handle(Bad, Never),
        ?assertEqual(<<"REJECTED">>, maps:get(<<"code">>, Reply))
    end, [C#{<<"actor_id">> => 0}, C#{<<"restaurant_id">> => -1}, C#{<<"guests">> => 0},
          C#{<<"request_id">> => <<>>}, C#{<<"slot_id">> => null},
          C#{<<"operation">> => <<"waitlist_respond">>, <<"entry_id">> => 1}]).

valid_leave_and_accept_test() ->
    F = fun(_) -> {ok, #{<<"code">> => <<"OK">>}} end,
    C = (command())#{<<"entry_id">> => 17, <<"offer_id">> => 20, <<"response">> => <<"accept">>},
    lists:foreach(fun(Op) ->
        {reply, #{<<"code">> := <<"OK">>}} = gw_waitlist:handle(C#{<<"operation">> => Op}, F)
    end, [<<"waitlist_leave">>, <<"waitlist_respond">>]).

retry_and_rejection_test() ->
    ?assertEqual({retry, db_down}, gw_waitlist:handle(command(), fun(_) -> {error, db_down} end)),
    {reply, Rejected} = gw_waitlist:handle(command(), fun(_) -> {rejected, <<"Not yours">>} end),
    ?assertEqual(<<"REJECTED">>, maps:get(<<"code">>, Rejected)),
    ?assertMatch({retry, _}, gw_waitlist:handle(command(), fun(_) -> {ok, #{}} end)).

routing_test() ->
    Body = iolist_to_binary(json:encode(command())),
    H = #{waitlist => fun(C) -> gw_waitlist:handle(C, fun(_) -> {error, db_down} end) end},
    ?assertEqual({retry, db_down}, gw_dispatch:handle(Body, 2, H)),
    ?assertMatch({reply, #{<<"code">> := <<"REJECTED">>}}, gw_dispatch:handle(Body, 1, H)).

scan_survives_failure_test() ->
    Self = self(),
    Due = fun(Id) -> Self ! {scan, Id},
        case Id of 1 -> error(db_down); 2 -> {ok, [10, 11]}; 3 -> {ok, [12]} end
    end,
    Expire = fun(Offer, Restaurant) -> Self ! {expire, Offer, Restaurant},
        case Offer of 10 -> {error, timeout}; _ -> {ok, #{<<"code">> => <<"EXPIRED">>}} end
    end,
    ok = gw_waitlist_recovery:scan([1, 2, 3], Due, Expire),
    Expected = [{scan, 1}, {scan, 2}, {expire, 10, 2}, {expire, 11, 2}, {scan, 3}, {expire, 12, 3}],
    lists:foreach(fun(Msg) -> receive Msg -> ok after 100 -> error(missing_scan) end end, Expected).

reply_replay_test() ->
    Result = #{<<"code">> => <<"OFFER_ACCEPTED">>, <<"reservation_id">> => 7},
    Command = (command())#{<<"operation">> => <<"waitlist_respond">>,
                           <<"offer_id">> => 4, <<"response">> => <<"accept">>},
    F = fun(_) -> {ok, Result} end,
    ?assertEqual(gw_waitlist:handle(Command, F), gw_waitlist:handle(Command, F)).

outbox_type_test() ->
    lists:foreach(fun(Type) ->
        Key = <<"restaurant.2.", Type/binary>>,
        Payload = iolist_to_binary(json:encode(#{<<"type">> => Type, <<"restaurant_id">> => 2})),
        ?assertEqual(Type, gw_outbox:event_type(Key, Payload)),
        ?assertException(error, {badmatch, _}, gw_outbox:event_type(<<"restaurant.3.group_changed">>, Payload))
    end, [<<"group_changed">>, <<"waitlist_changed">>]).
