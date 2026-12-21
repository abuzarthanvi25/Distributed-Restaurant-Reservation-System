-module(gw_group_tests).
-include_lib("eunit/include/eunit.hrl").

with_group(Ms, Test) ->
    {ok, Store} = gw_group_test_store:start_link(Ms),
    {ok, Sup} = gw_group_sup:start_link(),
    try
        {ok, Pid} = gw_group_sup:ensure(1, 1, gw_group_test_store),
        wait_state(Pid, pending, 100),
        Test(Pid)
    after
        unlink(Sup), exit(Sup, shutdown),
        Ref = monitor(process, Sup),
        receive {'DOWN', Ref, process, Sup, _} -> ok after 3000 -> error(supervisor_alive) end,
        gen_server:stop(Store)
    end.

command(Op, Id) ->
    #{<<"request_id">> => Id, <<"operation">> => Op, <<"actor_id">> => 2,
      <<"restaurant_id">> => 1, <<"group_id">> => 1, <<"response">> => <<"accept">>}.
accept(Id) -> command(<<"group_respond">>, Id).
code({reply, Reply}) -> maps:get(<<"code">>, Reply).

confirmation_and_replay_test() ->
    with_group(5000, fun(Pid) ->
        C = accept(<<"one">>),
        First = gw_group:command(Pid, C),
        ?assertEqual(<<"GROUP_CONFIRMED">>, code(First)),
        ?assertEqual(First, gw_group:command(Pid, C)),
        ?assertMatch(#{confirmed := 1}, gw_group_test_store:snapshot()),
        ?assertMatch({reply, #{<<"request_id">> := <<"one">>}}, First)
    end).

decline_releases_hold_test() ->
    with_group(5000, fun(Pid) ->
        C = (accept(<<"decline">>))#{<<"response">> => <<"decline">>},
        ?assertEqual(<<"RESPONDED">>, code(gw_group:command(Pid, C))),
        ?assertMatch(#{status := <<"CANCELLED">>, confirmed := 0}, gw_group_test_store:snapshot()),
        wait_state(Pid, closed, 100)
    end).

expiry_test() ->
    with_group(80, fun(Pid) ->
        wait_state(Pid, closed, 100),
        ?assertMatch(#{status := <<"EXPIRED">>}, gw_group_test_store:snapshot()),
        ?assertEqual(<<"GROUP_EXPIRED">>, code(gw_group:command(Pid, accept(<<"late">>))))
    end).

early_timer_obeys_database_deadline_test() ->
    with_group(5000, fun(Pid) ->
        ?assertMatch({ok, _}, gw_group_test_store:expire(1, 1)),
        ?assertMatch(#{status := <<"PENDING">>}, gw_group_test_store:snapshot()),
        wait_state(Pid, pending, 100)
    end).

unauthorized_member_test() ->
    with_group(5000, fun(Pid) ->
        C = (accept(<<"intruder">>))#{<<"actor_id">> => 99},
        ?assertEqual(<<"NOT_INVITED">>, code(gw_group:command(Pid, C))),
        ?assertMatch(#{status := <<"PENDING">>}, gw_group_test_store:snapshot())
    end).

request_reuse_with_changed_payload_test() ->
    with_group(5000, fun(Pid) ->
        C = accept(<<"same">>),
        gw_group:command(Pid, C),
        ?assertEqual(<<"REJECTED">>, code(gw_group:command(Pid, C#{<<"response">> => <<"decline">>})))
    end).

concurrent_confirmations_test() ->
    with_group(5000, fun(Pid) ->
        Parent = self(),
        [spawn(fun() -> Parent ! {done, gw_group:command(Pid, accept(integer_to_binary(N)))} end)
         || N <- lists:seq(1, 100)],
        Replies = [receive {done, R} -> R after 3000 -> error(timeout) end || _ <- lists:seq(1, 100)],
        ?assertEqual(1, length([R || R <- Replies, code(R) =:= <<"GROUP_CONFIRMED">>])),
        ?assertMatch(#{confirmed := 1}, gw_group_test_store:snapshot())
    end).

restart_preserves_deadline_test() ->
    with_group(150, fun(Pid) ->
        exit(Pid, kill),
        New = replacement(Pid, 100),
        wait_state(New, closed, 100),
        ?assertMatch(#{status := <<"EXPIRED">>, confirmed := 0}, gw_group_test_store:snapshot())
    end).

restart_recovers_committed_result_test() ->
    with_group(5000, fun(Pid) ->
        C = accept(<<"committed">>),
        Reply = gw_group:command(Pid, C),
        exit(Pid, kill),
        New = replacement(Pid, 100),
        wait_state(New, closed, 100),
        ?assertEqual(Reply, gw_group:command(New, C)),
        ?assertMatch(#{confirmed := 1}, gw_group_test_store:snapshot())
    end).

expiry_retries_database_outage_test() ->
    with_group(100, fun(Pid) ->
        ok = gw_group_test_store:fail(true),
        timer:sleep(160),
        ?assertEqual({retry, database_down}, gw_group:command(Pid, accept(<<"offline">>))),
        ok = gw_group_test_store:fail(false),
        wait_state(Pid, closed, 150),
        ?assertMatch(#{status := <<"EXPIRED">>, confirmed := 0}, gw_group_test_store:snapshot())
    end).

process_recreation_restores_expired_hold_test() ->
    with_group(80, fun(Pid) ->
        gen_statem:stop(Pid),
        timer:sleep(100),
        {ok, New} = gw_group_sup:ensure(1, 1, gw_group_test_store),
        wait_state(New, closed, 100),
        ?assertMatch(#{status := <<"EXPIRED">>}, gw_group_test_store:snapshot())
    end).

validation_test() ->
    C = accept(<<"valid">>),
    ?assertEqual(<<"REJECTED">>, code(gw_groups:handle(C#{<<"actor_id">> => 0}, gw_group_test_store))),
    ?assertEqual(<<"REJECTED">>, code(gw_groups:handle(C#{<<"response">> => <<"maybe">>}, gw_group_test_store))),
    %% migration 008: a group may name its table, but only as a positive id
    Create = #{<<"request_id">> => <<"create-bad-table">>, <<"operation">> => <<"group_create">>,
               <<"actor_id">> => 1, <<"restaurant_id">> => 1, <<"slot_id">> => 1,
               <<"invitees">> => [<<"customer2@gatherseat.test">>]},
    [?assertEqual(<<"REJECTED">>, code(gw_groups:handle(Create#{<<"table_id">> => Bad}, gw_group_test_store)))
     || Bad <- [0, -2, <<"4">>, 1.5]].

create_and_dispatch_test() ->
    with_group(5000, fun(_Pid) ->
        C = #{<<"request_id">> => <<"create">>, <<"operation">> => <<"group_create">>,
              <<"actor_id">> => 1, <<"restaurant_id">> => 1, <<"slot_id">> => 1,
              <<"invitees">> => [<<"customer2@gatherseat.test">>]},
        ?assertEqual(<<"GROUP_CREATED">>, code(gw_groups:handle(C, gw_group_test_store))),
        ?assertEqual(<<"GROUP_CONFIRMED">>, code(gw_groups:handle(accept(<<"respond">>), gw_group_test_store)))
    end).

wait_state(_Pid, State, 0) -> error({state_timeout, State});
wait_state(Pid, State, Tries) ->
    case sys:get_state(Pid) of
        {State, _} -> ok;
        _ -> timer:sleep(10), wait_state(Pid, State, Tries - 1)
    end.
replacement(_Old, 0) -> error(no_replacement);
replacement(Old, Tries) ->
    case gw_group_sup:ensure(1, 1, gw_group_test_store) of
        {ok, New} when New =/= Old -> New;
        _ -> timer:sleep(10), replacement(Old, Tries - 1)
    end.

recovery_scanner_restores_overdue_group_test() ->
    with_group(60, fun(Pid) ->
        gen_statem:stop(Pid),
        timer:sleep(80),
        {ok, Scanner} = gw_group_recovery:start_link(gw_group_test_store),
        try
            %% Scanner starts the group from the adapter's pending list.
            New = scanned_pid(100),
            wait_state(New, closed, 100),
            ?assertMatch(#{status := <<"EXPIRED">>}, gw_group_test_store:snapshot())
        after gen_server:stop(Scanner)
        end
    end).

scanned_pid(0) -> error(scanner_did_not_restore_group);
scanned_pid(Tries) ->
    case lists:keyfind({group, 1, 1}, 1, supervisor:which_children(gw_group_sup)) of
        {_, Pid, _, _} when is_pid(Pid) -> Pid;
        _ -> timer:sleep(10), scanned_pid(Tries - 1)
    end.

confirmation_expiry_race_test() ->
    %% Exercise both event orders at the persisted deadline.
    lists:foreach(fun(Delay) ->
        with_group(15, fun(Pid) ->
            Parent = self(),
            spawn(fun() ->
                timer:sleep(Delay),
                Parent ! {race_reply, gw_group:command(Pid, accept(<<"race">>))}
            end),
            receive {race_reply, _} -> ok after 3000 -> error(race_timeout) end,
            wait_state(Pid, closed, 100),
            Snapshot = gw_group_test_store:snapshot(),
            case maps:get(status, Snapshot) of
                <<"CONFIRMED">> -> ?assertEqual(1, maps:get(confirmed, Snapshot));
                <<"EXPIRED">> -> ?assertEqual(0, maps:get(confirmed, Snapshot))
            end
        end)
    end, [0, 15, 30]).
