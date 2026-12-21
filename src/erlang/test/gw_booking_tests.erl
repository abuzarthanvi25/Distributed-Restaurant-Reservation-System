-module(gw_booking_tests).
-include_lib("eunit/include/eunit.hrl").

command() ->
    #{<<"request_id">> => <<"book-1-abc">>, <<"operation">> => <<"book">>, <<"actor_id">> => 1,
      <<"restaurant_id">> => 1, <<"slot_id">> => 5, <<"guests">> => 3}.

never_called() -> fun(_, _, _, _, _, _) -> error(must_not_be_called) end.

confirmed_test() ->
    Book = fun(<<"book-1-abc">>, 1, 1, 5, 3, null) ->
               {ok, #{<<"code">> => <<"CONFIRMED">>, <<"reservation_id">> => 9, <<"table_id">> => 2}}
           end,
    ?assertEqual({reply, #{<<"request_id">> => <<"book-1-abc">>, <<"code">> => <<"CONFIRMED">>,
                           <<"reservation_id">> => 9, <<"table_id">> => 2}},
                 gw_booking:handle(command(), Book)).

business_refusals_are_replies_with_their_code_test() ->
    [begin
         Book = fun(_, _, _, _, _, _) -> {ok, #{<<"code">> => Code}} end,
         ?assertEqual({reply, #{<<"request_id">> => <<"book-1-abc">>, <<"code">> => Code}},
                      gw_booking:handle(command(), Book))
     end || Code <- [<<"NO_TABLE">>, <<"MEMBER_SLOT_CONFLICT">>, <<"SLOT_UNAVAILABLE">>, <<"CONFLICT">>,
                     <<"TABLE_TAKEN">>, <<"TABLE_UNSUITABLE">>]].

%% Migration 008: a chosen table is passed to the database; null (or no field) means any table that fits.
chosen_table_is_passed_on_test() ->
    Book = fun(_, _, _, _, _, 14) -> {ok, #{<<"code">> => <<"CONFIRMED">>, <<"reservation_id">> => 3,
                                             <<"table_id">> => 14}} end,
    {reply, Reply} = gw_booking:handle((command())#{<<"table_id">> => 14}, Book),
    ?assertEqual(14, maps:get(<<"table_id">>, Reply)).

null_table_means_any_table_test() ->
    Book = fun(_, _, _, _, _, null) -> {ok, #{<<"code">> => <<"CONFIRMED">>}} end,
    ?assertMatch({reply, #{<<"code">> := <<"CONFIRMED">>}},
                 gw_booking:handle((command())#{<<"table_id">> => null}, Book)).

only_contract_fields_are_passed_on_test() ->
    Book = fun(_, _, _, _, _, _) ->
               {ok, #{<<"code">> => <<"CONFIRMED">>, <<"reservation_id">> => 1, <<"table_id">> => 1,
                      <<"internal">> => <<"secret">>}}
           end,
    {reply, Reply} = gw_booking:handle(command(), Book),
    ?assertNot(maps:is_key(<<"internal">>, Reply)).

rejected_by_the_database_test() ->
    Book = fun(_, _, _, _, _, _) -> {rejected, <<"Request ID reused with different parameters">>} end,
    {reply, Reply} = gw_booking:handle(command(), Book),
    ?assertEqual(<<"REJECTED">>, maps:get(<<"code">>, Reply)),
    ?assertEqual(<<"Request ID reused with different parameters">>, maps:get(<<"message">>, Reply)).

%% Simulated database outage: no reply, the message goes back on the queue and is retried later.
database_error_means_retry_test() ->
    Book = fun(_, _, _, _, _, _) -> {error, {2013, <<"lost connection">>}} end,
    ?assertMatch({retry, {2013, _}}, gw_booking:handle(command(), Book)).

invalid_commands_are_rejected_without_touching_the_database_test() ->
    Bad = [maps:remove(<<"slot_id">>, command()),
           maps:remove(<<"request_id">>, command()),
           (command())#{<<"guests">> => 0},
           (command())#{<<"guests">> => <<"3">>},
           (command())#{<<"actor_id">> => -1},
           (command())#{<<"request_id">> => <<>>},
           (command())#{<<"request_id">> => binary:copy(<<"x">>, 101)},
           (command())#{<<"table_id">> => 0},
           (command())#{<<"table_id">> => <<"7">>},
           (command())#{<<"table_id">> => 1.5}],
    [begin
         {reply, Reply} = gw_booking:handle(Command, never_called()),
         ?assertEqual(<<"REJECTED">>, maps:get(<<"code">>, Reply))
     end || Command <- Bad].
