-module(gw_dispatch_tests).
-include_lib("eunit/include/eunit.hrl").

body(Map) -> iolist_to_binary(json:encode(Map)).

handlers() ->
    #{cancel => fun(_, _) -> {ok, <<"CANCELLED">>} end,
      book => fun(_, _, _, _, _, _) -> {ok, #{<<"code">> => <<"CONFIRMED">>, <<"reservation_id">> => 1,
                                          <<"table_id">> => 1}} end}.

cancel_command() ->
    #{<<"request_id">> => <<"c1">>, <<"operation">> => <<"cancel">>, <<"actor_id">> => 1,
      <<"restaurant_id">> => 1, <<"slot_id">> => 1, <<"reservation_id">> => 7}.

book_command() ->
    #{<<"request_id">> => <<"b1">>, <<"operation">> => <<"book">>, <<"actor_id">> => 1,
      <<"restaurant_id">> => 1, <<"slot_id">> => 1, <<"guests">> => 2}.

code({reply, Reply}) -> maps:get(<<"code">>, Reply).

routes_cancel_test() ->
    ?assertEqual(<<"CANCELLED">>, code(gw_dispatch:handle(body(cancel_command()), 1, handlers()))).

routes_book_test() ->
    ?assertEqual(<<"CONFIRMED">>, code(gw_dispatch:handle(body(book_command()), 1, handlers()))).

unknown_operation_is_unsupported_test() ->
    Command = (book_command())#{<<"operation">> => <<"teleport">>},
    {reply, Reply} = gw_dispatch:handle(body(Command), 1, handlers()),
    ?assertEqual(<<"UNSUPPORTED">>, maps:get(<<"code">>, Reply)),
    ?assertEqual(<<"b1">>, maps:get(<<"request_id">>, Reply)).

missing_operation_is_unsupported_test() ->
    Command = maps:remove(<<"operation">>, book_command()),
    ?assertEqual(<<"UNSUPPORTED">>, code(gw_dispatch:handle(body(Command), 1, handlers()))).

malformed_json_is_rejected_test() ->
    ?assertEqual(<<"REJECTED">>, code(gw_dispatch:handle(<<"{not json">>, 1, handlers()))).

json_that_is_not_an_object_is_rejected_test() ->
    ?assertEqual(<<"REJECTED">>, code(gw_dispatch:handle(<<"[1,2,3]">>, 1, handlers()))).

%% A queue belongs to one restaurant: a command for another restaurant is refused before any handler runs.
wrong_restaurant_queue_is_rejected_test() ->
    Never = #{cancel => fun(_, _) -> error(must_not_be_called) end,
              book => fun(_, _, _, _, _, _) -> error(must_not_be_called) end},
    {reply, Reply} = gw_dispatch:handle(body(book_command()), 2, Never),
    ?assertEqual(<<"REJECTED">>, maps:get(<<"code">>, Reply)),
    ?assertEqual(<<"b1">>, maps:get(<<"request_id">>, Reply)),
    ?assertEqual(<<"REJECTED">>, code(gw_dispatch:handle(body(cancel_command()), 2, Never))).

retry_is_passed_through_test() ->
    Failing = #{cancel => fun(_, _) -> {error, down} end,
                book => fun(_, _, _, _, _, _) -> {error, down} end},
    ?assertEqual({retry, down}, gw_dispatch:handle(body(book_command()), 1, Failing)),
    ?assertEqual({retry, down}, gw_dispatch:handle(body(cancel_command()), 1, Failing)).

routes_group_commands_test() ->
    Group = fun(C) -> {reply, #{<<"code">> => <<"GROUP_CREATED">>,
                              <<"request_id">> => maps:get(<<"request_id">>, C)}} end,
    lists:foreach(fun(Op) ->
        C = (book_command())#{<<"operation">> => Op},
        ?assertEqual(<<"GROUP_CREATED">>, code(gw_dispatch:handle(body(C), 1, #{group => Group}))),
        ?assertEqual(<<"REJECTED">>, code(gw_dispatch:handle(body(C), 2, #{group => Group})))
    end, [<<"group_create">>, <<"group_respond">>, <<"group_confirm">>, <<"group_cancel">>]).

handler_failure_is_not_malformed_json_test() ->
    H = #{group => fun(_) -> error(database_connection_lost) end},
    C = (book_command())#{<<"operation">> => <<"group_create">>},
    ?assertError(database_connection_lost, gw_dispatch:handle(body(C), 1, H)).
