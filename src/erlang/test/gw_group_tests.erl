%% Group bookings are stubs (see gw_group, gw_expiry and the group part of gw_db). These tests pin what the stubs
%% promise, so the rest of the system can rely on it until the real logic is written:
%% every group command is refused with REJECTED and never touches the database, and the sweeper does nothing.
%% The tests of the previous implementation (field validation, replies, sweep behaviour) are in git history:
%%   git show cdbf7b3:src/erlang/test/gw_group_tests.erl
-module(gw_group_tests).
-include_lib("eunit/include/eunit.hrl").

body(Map) -> iolist_to_binary(json:encode(Map)).

create_command() ->
    #{<<"request_id">> => <<"gc-1-a">>, <<"operation">> => <<"group_create">>, <<"actor_id">> => 1,
      <<"restaurant_id">> => 1, <<"slot_id">> => 3, <<"invitees">> => [<<"bob@example.com">>]}.

respond_command() ->
    #{<<"request_id">> => <<"gr-2-a">>, <<"operation">> => <<"group_respond">>, <<"actor_id">> => 2,
      <<"restaurant_id">> => 1, <<"group_id">> => 9, <<"response">> => <<"accept">>}.

confirm_command() ->
    #{<<"request_id">> => <<"gf-1-a">>, <<"operation">> => <<"group_confirm">>, <<"actor_id">> => 1,
      <<"restaurant_id">> => 1, <<"group_id">> => 9}.

cancel_command() ->
    #{<<"request_id">> => <<"gx-1-a">>, <<"operation">> => <<"group_cancel">>, <<"actor_id">> => 1,
      <<"restaurant_id">> => 1, <<"group_id">> => 9}.

%% Handlers that fail the test if the stub ever calls the database.
handlers() ->
    Never = fun(_) -> error(must_not_be_called) end,
    #{group_create => fun(_, _, _, _, _) -> error(must_not_be_called) end,
      group_respond => fun(_, _, _) -> error(must_not_be_called) end,
      group_confirm => fun(_, _, _) -> error(must_not_be_called) end,
      group_cancel => fun(_, _) -> Never(x) end}.

refused_test_() ->
    [{atom_to_list(Name),
      fun() ->
              {reply, Reply} = gw_dispatch:handle(body(Command), 1, handlers()),
              ?assertEqual(<<"REJECTED">>, maps:get(<<"code">>, Reply)),
              ?assertEqual(<<"Group bookings are not implemented">>, maps:get(<<"message">>, Reply)),
              ?assertEqual(maps:get(<<"request_id">>, Command), maps:get(<<"request_id">>, Reply))
      end}
     || {Name, Command} <- [{create, create_command()}, {respond, respond_command()},
                            {confirm, confirm_command()}, {cancel, cancel_command()}]].

wrong_restaurant_is_still_refused_by_the_dispatcher_test() ->
    {reply, Reply} = gw_dispatch:handle(body(create_command()), 2, handlers()),
    ?assertEqual(<<"REJECTED">>, maps:get(<<"code">>, Reply)),
    ?assertEqual(<<"Command was sent to the wrong restaurant queue">>, maps:get(<<"message">>, Reply)).

database_wrappers_refuse_without_a_connection_test() ->
    Refused = {rejected, <<"Group bookings are not implemented">>},
    ?assertEqual(Refused, gw_db:create_group(none, <<"r">>, 1, 1, 1, [<<"a@x.io">>])),
    ?assertEqual(Refused, gw_db:respond_group(none, 1, 1, <<"accept">>)),
    ?assertEqual(Refused, gw_db:confirm_group(none, <<"r">>, 1, 1)),
    ?assertEqual(Refused, gw_db:cancel_group(none, 1, 1)).

sweeper_has_nothing_to_do_test() ->
    ?assertEqual({ok, [] }, gw_db:expired_group_ids(none)),
    ?assertMatch({ok, #{<<"code">> := <<"NOOP">>}}, gw_db:expire_group(none, 1)),
    ?assertEqual({ok, 0}, gw_expiry:sweep(fun() -> error(must_not_be_called) end,
                                          fun(_) -> error(must_not_be_called) end)).

emails_are_trimmed_lowercased_sorted_and_deduplicated_test() ->
    ?assertEqual([<<"a@x.com">>, <<"b@x.com">>],
                 gw_group:normalise_emails([<<" B@X.com ">>, <<"a@x.com">>, <<"A@x.COM">>])).
