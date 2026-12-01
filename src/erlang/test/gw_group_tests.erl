-module(gw_group_tests).
-include_lib("eunit/include/eunit.hrl").

body(Map) -> iolist_to_binary(json:encode(Map)).

create_command() ->
    #{<<"request_id">> => <<"gc-1-a">>, <<"operation">> => <<"group_create">>, <<"actor_id">> => 1,
      <<"restaurant_id">> => 1, <<"slot_id">> => 3,
      <<"invitees">> => [<<"bob@example.com">>, <<"carol@example.com">>]}.

respond_command() ->
    #{<<"request_id">> => <<"gr-2-a">>, <<"operation">> => <<"group_respond">>, <<"actor_id">> => 2,
      <<"restaurant_id">> => 1, <<"group_id">> => 9, <<"response">> => <<"accept">>}.

confirm_command() ->
    #{<<"request_id">> => <<"gf-1-a">>, <<"operation">> => <<"group_confirm">>, <<"actor_id">> => 1,
      <<"restaurant_id">> => 1, <<"group_id">> => 9}.

cancel_command() ->
    #{<<"request_id">> => <<"gx-1-a">>, <<"operation">> => <<"group_cancel">>, <<"actor_id">> => 1,
      <<"restaurant_id">> => 1, <<"group_id">> => 9}.

ok_fun(Result) -> fun(_) -> {ok, Result} end.

%% ---- create ----

create_passes_the_fields_to_the_database_test() ->
    Self = self(),
    Fun = fun(RequestId, ActorId, RestaurantId, SlotId, Emails) ->
              Self ! {called, RequestId, ActorId, RestaurantId, SlotId, Emails},
              {ok, #{<<"code">> => <<"GROUP_CREATED">>, <<"group_id">> => 9, <<"table_id">> => 4,
                     <<"deadline_at">> => <<"2030-01-01T12:00:00">>, <<"secret">> => <<"dropped">>}}
          end,
    {reply, Reply} = gw_group:handle(create, create_command(), Fun),
    receive {called, <<"gc-1-a">>, 1, 1, 3, [<<"bob@example.com">>, <<"carol@example.com">>]} -> ok
    after 0 -> ?assert(false) end,
    ?assertEqual(<<"GROUP_CREATED">>, maps:get(<<"code">>, Reply)),
    ?assertEqual(9, maps:get(<<"group_id">>, Reply)),
    ?assertEqual(<<"gc-1-a">>, maps:get(<<"request_id">>, Reply)),
    ?assertNot(maps:is_key(<<"secret">>, Reply)).

create_without_invitees_is_rejected_test() ->
    Command = maps:remove(<<"invitees">>, create_command()),
    {reply, Reply} = gw_group:handle(create, Command, fun(_, _, _, _, _) -> error(must_not_be_called) end),
    ?assertEqual(<<"REJECTED">>, maps:get(<<"code">>, Reply)).

create_with_empty_or_non_text_invitees_is_rejected_test() ->
    Fun = fun(_, _, _, _, _) -> error(must_not_be_called) end,
    lists:foreach(
      fun(Invitees) ->
              {reply, Reply} = gw_group:handle(create, (create_command())#{<<"invitees">> => Invitees}, Fun),
              ?assertEqual(<<"REJECTED">>, maps:get(<<"code">>, Reply))
      end,
      [[], [42], <<"bob@example.com">>, [<<"a">>], lists:duplicate(50, <<"x@example.com">>)]).

create_with_a_bad_request_id_is_rejected_test() ->
    Fun = fun(_, _, _, _, _) -> error(must_not_be_called) end,
    lists:foreach(
      fun(RequestId) ->
              {reply, Reply} = gw_group:handle(create, (create_command())#{<<"request_id">> => RequestId}, Fun),
              ?assertEqual(<<"REJECTED">>, maps:get(<<"code">>, Reply))
      end,
      [<<>>, 7, null, binary:copy(<<"x">>, 101)]).

business_refusal_is_a_reply_test() ->
    Fun = fun(_, _, _, _, _) -> {ok, #{<<"code">> => <<"UNKNOWN_INVITEE">>}} end,
    {reply, Reply} = gw_group:handle(create, create_command(), Fun),
    ?assertEqual(<<"UNKNOWN_INVITEE">>, maps:get(<<"code">>, Reply)).

database_error_is_retried_test() ->
    Fun = fun(_, _, _, _, _) -> {error, closed} end,
    ?assertEqual({retry, closed}, gw_group:handle(create, create_command(), Fun)).

rejected_by_the_database_is_a_reply_test() ->
    Fun = fun(_, _, _, _, _) -> {rejected, <<"Duplicate invitees">>} end,
    {reply, Reply} = gw_group:handle(create, create_command(), Fun),
    ?assertEqual(<<"REJECTED">>, maps:get(<<"code">>, Reply)),
    ?assertEqual(<<"Duplicate invitees">>, maps:get(<<"message">>, Reply)).

unexpected_result_is_retried_test() ->
    Fun = fun(_, _, _, _, _) -> {ok, #{<<"no_code">> => 1}} end,
    ?assertMatch({retry, {unexpected_result, _}}, gw_group:handle(create, create_command(), Fun)).

%% ---- respond, confirm, cancel ----

respond_passes_group_actor_and_answer_test() ->
    Self = self(),
    Fun = fun(GroupId, UserId, Response) ->
              Self ! {called, GroupId, UserId, Response},
              {ok, #{<<"code">> => <<"RESPONDED">>, <<"group_id">> => GroupId, <<"response">> => <<"ACCEPTED">>}}
          end,
    {reply, Reply} = gw_group:handle(respond, respond_command(), Fun),
    receive {called, 9, 2, <<"accept">>} -> ok after 0 -> ?assert(false) end,
    ?assertEqual(<<"RESPONDED">>, maps:get(<<"code">>, Reply)),
    ?assertEqual(<<"ACCEPTED">>, maps:get(<<"response">>, Reply)).

respond_with_an_unknown_answer_is_rejected_test() ->
    Command = (respond_command())#{<<"response">> => <<"maybe">>},
    {reply, Reply} = gw_group:handle(respond, Command, fun(_, _, _) -> error(must_not_be_called) end),
    ?assertEqual(<<"REJECTED">>, maps:get(<<"code">>, Reply)).

confirm_returns_the_reservation_test() ->
    Fun = fun(<<"gf-1-a">>, 9, 1) ->
                  {ok, #{<<"code">> => <<"GROUP_CONFIRMED">>, <<"group_id">> => 9,
                         <<"reservation_id">> => 31, <<"table_id">> => 4, <<"guests">> => 3}}
          end,
    {reply, Reply} = gw_group:handle(confirm, confirm_command(), Fun),
    ?assertEqual(<<"GROUP_CONFIRMED">>, maps:get(<<"code">>, Reply)),
    ?assertEqual(31, maps:get(<<"reservation_id">>, Reply)),
    ?assertEqual(3, maps:get(<<"guests">>, Reply)).

confirm_without_a_group_is_rejected_test() ->
    Command = maps:remove(<<"group_id">>, confirm_command()),
    {reply, Reply} = gw_group:handle(confirm, Command, fun(_, _, _) -> error(must_not_be_called) end),
    ?assertEqual(<<"REJECTED">>, maps:get(<<"code">>, Reply)).

cancel_returns_the_code_test() ->
    Fun = fun(9, 1) -> {ok, #{<<"code">> => <<"GROUP_CANCELLED">>, <<"group_id">> => 9}} end,
    {reply, Reply} = gw_group:handle(cancel, cancel_command(), Fun),
    ?assertEqual(<<"GROUP_CANCELLED">>, maps:get(<<"code">>, Reply)).

%% ---- emails ----

emails_are_trimmed_lowercased_sorted_and_deduplicated_test() ->
    ?assertEqual([<<"a@x.com">>, <<"b@x.com">>],
                 gw_group:normalise_emails([<<" B@X.com ">>, <<"a@x.com">>, <<"A@x.COM">>])).

%% ---- dispatch ----

handlers() ->
    #{group_create => fun(_, _, _, _, _) -> {ok, #{<<"code">> => <<"GROUP_CREATED">>}} end,
      group_respond => fun(_, _, _) -> {ok, #{<<"code">> => <<"RESPONDED">>}} end,
      group_confirm => fun(_, _, _) -> {ok, #{<<"code">> => <<"GROUP_CONFIRMED">>}} end,
      group_cancel => fun(_, _) -> {ok, #{<<"code">> => <<"GROUP_CANCELLED">>}} end}.

code({reply, Reply}) -> maps:get(<<"code">>, Reply).

dispatch_routes_the_four_group_operations_test() ->
    ?assertEqual(<<"GROUP_CREATED">>, code(gw_dispatch:handle(body(create_command()), 1, handlers()))),
    ?assertEqual(<<"RESPONDED">>, code(gw_dispatch:handle(body(respond_command()), 1, handlers()))),
    ?assertEqual(<<"GROUP_CONFIRMED">>, code(gw_dispatch:handle(body(confirm_command()), 1, handlers()))),
    ?assertEqual(<<"GROUP_CANCELLED">>, code(gw_dispatch:handle(body(cancel_command()), 1, handlers()))).

dispatch_refuses_a_group_command_for_another_restaurant_test() ->
    ?assertEqual(<<"REJECTED">>, code(gw_dispatch:handle(body(create_command()), 2, handlers()))).

%% ---- expiry sweep ----

sweep_expires_every_listed_group_test() ->
    Self = self(),
    ListFun = fun() -> {ok, [5, 6, 7]} end,
    ExpireFun = fun(Id) -> Self ! {expired, Id}, {ok, #{<<"code">> => <<"GROUP_EXPIRED">>}} end,
    ?assertEqual({ok, 3}, gw_expiry:sweep(ListFun, ExpireFun)),
    ?assertEqual([5, 6, 7], [receive {expired, Id} -> Id after 0 -> none end || _ <- [1, 2, 3]]).

sweep_does_not_count_groups_decided_in_the_meantime_test() ->
    ExpireFun = fun(5) -> {ok, #{<<"code">> => <<"NOOP">>, <<"status">> => <<"CONFIRMED">>}};
                   (6) -> {ok, #{<<"code">> => <<"GROUP_EXPIRED">>}} end,
    ?assertEqual({ok, 1}, gw_expiry:sweep(fun() -> {ok, [5, 6]} end, ExpireFun)).

sweep_with_nothing_to_do_is_ok_test() ->
    ?assertEqual({ok, 0}, gw_expiry:sweep(fun() -> {ok, []} end, fun(_) -> error(must_not_be_called) end)).

sweep_stops_at_the_first_database_error_test() ->
    Self = self(),
    ExpireFun = fun(5) -> Self ! five, {error, closed};
                   (6) -> Self ! six, {ok, #{<<"code">> => <<"GROUP_EXPIRED">>}} end,
    ?assertEqual({error, closed}, gw_expiry:sweep(fun() -> {ok, [5, 6]} end, ExpireFun)),
    receive five -> ok after 0 -> ?assert(false) end,
    receive six -> ?assert(false) after 0 -> ok end.

sweep_reports_a_failing_list_test() ->
    ?assertEqual({error, timeout}, gw_expiry:sweep(fun() -> {error, timeout} end, ok_fun(#{}))).
