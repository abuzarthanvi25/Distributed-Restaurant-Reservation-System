-module(gw_cancel_tests).
-include_lib("eunit/include/eunit.hrl").

command() ->
    #{<<"request_id">> => <<"r1">>, <<"operation">> => <<"cancel">>, <<"actor_id">> => 1,
      <<"restaurant_id">> => 1, <<"slot_id">> => 1, <<"reservation_id">> => 7}.

cancelled_test() ->
    ?assertEqual({reply, #{<<"request_id">> => <<"r1">>, <<"code">> => <<"CANCELLED">>,
                           <<"reservation_id">> => 7}},
                 gw_cancel:handle(command(), fun(7, 1) -> {ok, <<"CANCELLED">>} end)).

already_cancelled_test() ->
    {reply, Reply} = gw_cancel:handle(command(), fun(_, _) -> {ok, <<"ALREADY_CANCELLED">>} end),
    ?assertEqual(<<"ALREADY_CANCELLED">>, maps:get(<<"code">>, Reply)).

rejected_test() ->
    {reply, Reply} = gw_cancel:handle(command(), fun(_, _) -> {rejected, <<"nope">>} end),
    ?assertEqual(<<"REJECTED">>, maps:get(<<"code">>, Reply)),
    ?assertEqual(<<"nope">>, maps:get(<<"message">>, Reply)).

%% Simulated database outage: no reply, the caller must put the message back on the queue.
database_error_means_retry_test() ->
    ?assertMatch({retry, {1045, _}},
                 gw_cancel:handle(command(), fun(_, _) -> {error, {1045, <<"x">>}} end)).

missing_fields_test() ->
    Command = maps:remove(<<"reservation_id">>, command()),
    {reply, Reply} = gw_cancel:handle(Command, fun(_, _) -> error(must_not_be_called) end),
    ?assertEqual(<<"REJECTED">>, maps:get(<<"code">>, Reply)).

wrong_field_types_test() ->
    Command = (command())#{<<"actor_id">> => <<"1">>},
    {reply, Reply} = gw_cancel:handle(Command, fun(_, _) -> error(must_not_be_called) end),
    ?assertEqual(<<"REJECTED">>, maps:get(<<"code">>, Reply)).
