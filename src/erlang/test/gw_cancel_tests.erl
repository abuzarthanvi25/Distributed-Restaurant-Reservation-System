-module(gw_cancel_tests).
-include_lib("eunit/include/eunit.hrl").

command(Operation) ->
    iolist_to_binary(json:encode(#{<<"request_id">> => <<"r1">>, <<"operation">> => Operation,
        <<"actor_id">> => 1, <<"restaurant_id">> => 1, <<"slot_id">> => 1, <<"reservation_id">> => 7})).

cancelled_test() ->
    ?assertEqual({reply, #{<<"request_id">> => <<"r1">>, <<"code">> => <<"CANCELLED">>,
                           <<"reservation_id">> => 7}},
                 gw_cancel:handle(command(<<"cancel">>), fun(7, 1) -> {ok, <<"CANCELLED">>} end)).

already_cancelled_test() ->
    {reply, Reply} = gw_cancel:handle(command(<<"cancel">>), fun(_, _) -> {ok, <<"ALREADY_CANCELLED">>} end),
    ?assertEqual(<<"ALREADY_CANCELLED">>, maps:get(<<"code">>, Reply)).

rejected_test() ->
    {reply, Reply} = gw_cancel:handle(command(<<"cancel">>), fun(_, _) -> {rejected, <<"nope">>} end),
    ?assertEqual(<<"REJECTED">>, maps:get(<<"code">>, Reply)),
    ?assertEqual(<<"nope">>, maps:get(<<"message">>, Reply)).

%% Simulated database outage: no reply, the caller must put the message back on the queue.
database_error_means_retry_test() ->
    ?assertMatch({retry, {1045, _}},
                 gw_cancel:handle(command(<<"cancel">>), fun(_, _) -> {error, {1045, <<"x">>}} end)).

unsupported_operation_test() ->
    {reply, Reply} = gw_cancel:handle(command(<<"book">>), fun(_, _) -> error(must_not_be_called) end),
    ?assertEqual(<<"UNSUPPORTED">>, maps:get(<<"code">>, Reply)).

malformed_json_test() ->
    {reply, Reply} = gw_cancel:handle(<<"{not json">>, fun(_, _) -> error(must_not_be_called) end),
    ?assertEqual(<<"REJECTED">>, maps:get(<<"code">>, Reply)).

missing_fields_test() ->
    Body = iolist_to_binary(json:encode(#{<<"request_id">> => <<"r">>, <<"operation">> => <<"cancel">>})),
    {reply, Reply} = gw_cancel:handle(Body, fun(_, _) -> error(must_not_be_called) end),
    ?assertEqual(<<"REJECTED">>, maps:get(<<"code">>, Reply)).
