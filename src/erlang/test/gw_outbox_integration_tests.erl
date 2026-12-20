%% Opt-in, destructive only to this test's fixtures. Requires an isolated sample
%% database with migration 005, RabbitMQ and no other GatherSeat worker running.
-module(gw_outbox_integration_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("amqp_client/include/amqp_client.hrl").

live_outbox_test_() ->
    case os:getenv("GATHERSEAT_RUN_OUTBOX_TEST") of
        "1" -> {timeout, 120, fun live/0};
        _ -> []
    end.

live() ->
    process_flag(trap_exit, true),
    {ok, _} = application:ensure_all_started(amqp_client),
    {ok, Db} = gw_db:connect(),
    {ok, Conn} = amqp_connection:start(gw_config:amqp_params()),
    {ok, Channel} = amqp_connection:open_channel(Conn),
    Queue = <<"outbox-test-", (binary:encode_hex(crypto:strong_rand_bytes(8)))/binary>>,
    Exchange = <<"gatherseat.events.v1">>,
    #'exchange.declare_ok'{} = amqp_channel:call(Channel,
        #'exchange.declare'{exchange = Exchange, type = <<"topic">>, durable = true}),
    #'queue.declare_ok'{} = amqp_channel:call(Channel,
        #'queue.declare'{queue = Queue, durable = true}),
    try
        {Group, Slot} = new_group(Db),
        {Id, EventId} = event_row(Db, Group),
        {ok, _} = application:ensure_all_started(gatherseat_worker),
        %% Mandatory unroutable publishes must not mark the outbox row sent.
        wait(fun() ->
            case gw_outbox:status() of
                #{last_error := Error} when is_binary(Error) -> binary:match(Error, <<"unroutable">>) =/= nomatch;
                _ -> false
            end
        end),
        ?assertEqual(false, sent(Db, Id)),
        #'queue.bind_ok'{} = amqp_channel:call(Channel,
            #'queue.bind'{queue = Queue, exchange = Exchange, routing_key = <<"restaurant.*.group_changed">>}),
        First = next_event(Channel, Queue),
        ?assertEqual(EventId, maps:get(<<"event_id">>, First)),
        ?assertEqual([1, 2], lists:sort(maps:get(<<"user_ids">>, First))),
        wait(fun() -> sent(Db, Id) end),
        crash_after_confirm(Db, Channel, Queue),
        two_publishers(Db, Channel, Queue),
        expiry_recovery(Db, Channel, Queue, Group, Slot),
        broker_recovery(Db, Channel, Queue),
        group_command_crash(Db, Channel),
        group_round_trip(Db, Channel),
        whole_worker_restart(Db, Channel, Queue),
        io:format("PASS live outbox: unroutable retry, confirmed delivery, crash replay, competing publishers, expiry, broker reconnect and group command recovery~n")
    after
        application:unset_env(gatherseat_worker, test_outbox_after_confirm),
        application:unset_env(gatherseat_worker, test_before_reply),
        application:stop(gatherseat_worker),
        amqp_channel:call(Channel, #'queue.delete'{queue = Queue}),
        amqp_connection:close(Conn),
        cleanup(Db),
        mysql:stop(Db)
    end.

crash_after_confirm(Db, Channel, Queue) ->
    ok = supervisor:terminate_child(gatherseat_worker, gw_outbox),
    {Group, _} = new_group(Db),
    {Id, EventId} = event_row(Db, Group),
    Parent = self(),
    Hook = fun(#{event_id := E}) when E =:= EventId ->
                   Parent ! {published_before_mark, self(), E},
                   receive continue -> ok after 10000 -> error(test_release_timeout) end;
              (_) -> ok
           end,
    application:set_env(gatherseat_worker, test_outbox_after_confirm, Hook),
    {ok, Original} = supervisor:restart_child(gatherseat_worker, gw_outbox),
    receive {published_before_mark, Original, EventId} -> ok after 10000 -> error(no_first_publish) end,
    ?assertEqual(false, sent(Db, Id)),
    One = next_event(Channel, Queue),
    exit(Original, kill),
    Replacement = receive
        {published_before_mark, New, EventId} when New =/= Original -> New
        after 10000 -> error(no_republished_event)
    end,
    Two = next_event(Channel, Queue),
    ?assertEqual(One, Two),
    application:unset_env(gatherseat_worker, test_outbox_after_confirm),
    Replacement ! continue,
    wait(fun() -> sent(Db, Id) end).

two_publishers(Db, Channel, Queue) ->
    {ok, Extra} = gen_server:start_link(gw_outbox, [], []),
    try
        Events = [begin {G, _} = new_group(Db), event_row(Db, G) end || _ <- lists:seq(1, 6)],
        Received = [maps:get(<<"event_id">>, next_event(Channel, Queue)) || _ <- Events],
        ?assertEqual(lists:sort([E || {_, E} <- Events]), lists:sort(Received)),
        [wait(fun() -> sent(Db, Id) end) || {Id, _} <- Events],
        ?assertEqual(#'basic.get_empty'{}, get_event(Channel, Queue))
    after gen_server:stop(Extra)
    end.

expiry_recovery(Db, Channel, Queue, Group, _Slot) ->
    {ok, Pid} = gw_group_sup:ensure(Group, 2, gw_db),
    _ = sys:get_state(Pid),
    ok = mysql:query(Db, <<"UPDATE group_booking SET deadline_at=NOW(6)-INTERVAL 1 SECOND WHERE id=?">>, [Group]),
    exit(Pid, kill),
    wait(fun() ->
        {ok, #{status := Status}} = gw_db:load(Group, 2),
        Status =:= <<"EXPIRED">>
    end),
    Event = next_event(Channel, Queue),
    ?assertEqual(Group, maps:get(<<"group_id">>, Event)),
    ?assertEqual(<<"EXPIRED">>, maps:get(<<"status">>, Event)),
    {ok, Replacement} = gw_group_sup:ensure(Group, 2, gw_db),
    ?assertNotEqual(Pid, Replacement),
    ?assert(is_process_alive(Replacement)),
    {ok, _, [[0]]} = mysql:query(Db, <<"SELECT COUNT(*) FROM table_allocation WHERE group_id=?">>, [Group]).

broker_recovery(Db, Channel, Queue) ->
    ok = supervisor:terminate_child(gatherseat_worker, gw_outbox),
    Port = os:getenv("GATHERSEAT_AMQP_PORT"),
    os:putenv("GATHERSEAT_AMQP_PORT", "1"),
    try
        {ok, _} = supervisor:restart_child(gatherseat_worker, gw_outbox),
        {G, _} = new_group(Db),
        {Id, EventId} = event_row(Db, G),
        wait(fun() -> maps:get(last_error, gw_outbox:status(), null) =/= null end),
        ?assertEqual(false, sent(Db, Id)),
        os:putenv("GATHERSEAT_AMQP_PORT", Port),
        Event = next_event(Channel, Queue),
        ?assertEqual(EventId, maps:get(<<"event_id">>, Event)),
        wait(fun() -> sent(Db, Id) end)
    after os:putenv("GATHERSEAT_AMQP_PORT", Port)
    end.

group_command_crash(Db, Channel) ->
    {G, _} = new_group(Db),
    Request = unique(),
    Parent = self(),
    Hook = fun(#{<<"request_id">> := R} = Reply, false) when R =:= Request ->
                   Parent ! {group_committed, self(), Reply},
                   receive after 10000 -> error(test_did_not_kill_consumer) end;
              (_, _) -> ok
           end,
    application:set_env(gatherseat_worker, test_before_reply, Hook),
    #'queue.declare_ok'{queue = Replies} = amqp_channel:call(Channel, #'queue.declare'{exclusive = true}),
    Command = #{<<"operation">> => <<"group_respond">>, <<"request_id">> => Request,
                <<"actor_id">> => 2, <<"restaurant_id">> => 2, <<"group_id">> => G,
                <<"response">> => <<"accept">>},
    ok = amqp_channel:call(Channel,
        #'basic.publish'{exchange = gw_config:exchange(), routing_key = gw_config:routing_key(2)},
        #amqp_msg{props = #'P_basic'{reply_to = Replies, correlation_id = Request, delivery_mode = 2},
                  payload = iolist_to_binary(json:encode(Command))}),
    {Consumer, Original} = receive
        {group_committed, P, R} -> {P, R}
        after 10000 -> error(no_committed_group_command)
    end,
    ?assertEqual(<<"GROUP_CONFIRMED">>, maps:get(<<"code">>, Original)),
    Reservation = maps:get(<<"reservation_id">>, Original),
    ?assertEqual(#'basic.get_empty'{}, get_event(Channel, Replies)),
    exit(Consumer, kill),
    Replay = next_event(Channel, Replies),
    ?assertEqual(Original, Replay),
    {ok, _, [[Reservation]]} = mysql:query(Db,
        <<"SELECT id FROM reservation WHERE request_id=?">>, [<<"group-", (integer_to_binary(G))/binary>>]),
    {ok, _, [[1]]} = mysql:query(Db,
        <<"SELECT COUNT(*) FROM table_allocation WHERE reservation_id=?">>, [Reservation]),
    application:unset_env(gatherseat_worker, test_before_reply).

new_slot(Db) ->
    ok = mysql:query(Db, <<"INSERT INTO dining_slot(starts_at,ends_at) VALUES "
                          "('2051-01-01 19:00:00','2051-01-01 21:00:00')">>),
    Slot = mysql:insert_id(Db),
    put(slots, [Slot | get_list(slots)]),
    ok = mysql:query(Db, <<"INSERT INTO restaurant_slot VALUES (2,?)">>, [Slot]),
    Slot.

new_group(Db) ->
    Request = unique(),
    Slot = new_slot(Db),
    {ok, #{<<"code">> := <<"GROUP_CREATED">>, <<"group_id">> := G}} = gw_db:execute(
        #{<<"operation">> => <<"group_create">>, <<"request_id">> => Request,
          <<"actor_id">> => 1, <<"restaurant_id">> => 2, <<"slot_id">> => Slot,
          <<"invitees">> => [<<"customer2@gatherseat.test">>]}),
    put(groups, [G | get_list(groups)]),
    {G, Slot}.

unique() -> <<"outbox-", (binary:encode_hex(crypto:strong_rand_bytes(12)))/binary>>.
get_list(Key) -> case get(Key) of undefined -> []; List -> List end.
event_row(Db, Group) ->
    {ok, _, [[Id, EventId]]} = mysql:query(Db,
        <<"SELECT id,event_id FROM event_outbox WHERE payload->>'$.group_id'=? ORDER BY id LIMIT 1">>,
        [integer_to_binary(Group)]),
    {Id, EventId}.
sent(Db, Id) ->
    {ok, _, [[Flag]]} = mysql:query(Db,
        <<"SELECT published_at IS NOT NULL FROM event_outbox WHERE id=?">>, [Id]),
    Flag =:= 1.
get_event(Channel, Queue) -> amqp_channel:call(Channel, #'basic.get'{queue = Queue, no_ack = true}).
next_event(Channel, Queue) -> next_event(Channel, Queue, 250).
next_event(_Channel, _Queue, 0) -> error(event_timeout);
next_event(Channel, Queue, Tries) ->
    case get_event(Channel, Queue) of
        {#'basic.get_ok'{}, #amqp_msg{payload = Body}} -> json:decode(Body);
        #'basic.get_empty'{} -> timer:sleep(40), next_event(Channel, Queue, Tries - 1)
    end.
wait(Fun) -> wait(Fun, 300).
wait(_Fun, 0) -> error(condition_timeout);
wait(Fun, N) -> case Fun() of true -> ok; _ -> timer:sleep(20), wait(Fun, N - 1) end.

cleanup(Db) ->
    lists:foreach(fun(G) ->
        {ok, _, Rows} = mysql:query(Db, <<"SELECT reservation_id FROM group_booking WHERE id=?">>, [G]),
        ok = mysql:query(Db, <<"DELETE FROM event_outbox WHERE payload->>'$.group_id'=?">>, [integer_to_binary(G)]),
        ok = mysql:query(Db, <<"DELETE FROM table_allocation WHERE group_id=?">>, [G]),
        ok = mysql:query(Db, <<"DELETE FROM group_member WHERE group_id=?">>, [G]),
        ok = mysql:query(Db, <<"DELETE FROM command_result WHERE result_payload->>'$.group_id'=?">>, [integer_to_binary(G)]),
        ok = mysql:query(Db, <<"DELETE FROM group_booking WHERE id=?">>, [G]),
        lists:foreach(fun([null]) -> ok; ([R]) ->
            ok = mysql:query(Db, <<"DELETE FROM table_allocation WHERE reservation_id=?">>, [R]),
            ok = mysql:query(Db, <<"DELETE FROM reservation WHERE id=?">>, [R])
        end, Rows)
    end, get_list(groups)),
    lists:foreach(fun(Slot) ->
        ok = mysql:query(Db, <<"DELETE FROM restaurant_slot WHERE slot_id=?">>, [Slot]),
        ok = mysql:query(Db, <<"DELETE FROM dining_slot WHERE id=?">>, [Slot])
    end, get_list(slots)).


group_round_trip(Db, Channel) ->
    Slot = new_slot(Db),
    Create = #{<<"operation">> => <<"group_create">>, <<"request_id">> => unique(),
               <<"actor_id">> => 1, <<"restaurant_id">> => 2, <<"slot_id">> => Slot,
               <<"invitees">> => [<<"customer2@gatherseat.test">>]},
    Created = broker_call(Channel, Create),
    ?assertEqual(<<"GROUP_CREATED">>, maps:get(<<"code">>, Created)),
    G = maps:get(<<"group_id">>, Created),
    put(groups, [G | get_list(groups)]),
    Cancel = #{<<"operation">> => <<"group_cancel">>, <<"request_id">> => unique(),
               <<"actor_id">> => 1, <<"restaurant_id">> => 2, <<"group_id">> => G},
    Cancelled = broker_call(Channel, Cancel),
    ?assertEqual(<<"GROUP_CANCELLED">>, maps:get(<<"code">>, Cancelled)),
    ?assertEqual(Cancelled, broker_call(Channel, Cancel)).

broker_call(Channel, Command) ->
    Request = maps:get(<<"request_id">>, Command),
    #'queue.declare_ok'{queue = Replies} = amqp_channel:call(Channel, #'queue.declare'{exclusive = true}),
    ok = amqp_channel:call(Channel,
        #'basic.publish'{exchange = gw_config:exchange(), routing_key = gw_config:routing_key(2)},
        #amqp_msg{props = #'P_basic'{reply_to = Replies, correlation_id = Request, delivery_mode = 2},
                  payload = iolist_to_binary(json:encode(Command))}),
    Reply = next_event(Channel, Replies),
    ?assertEqual(Request, maps:get(<<"request_id">>, Reply)),
    Reply.

whole_worker_restart(Db, Channel, Queue) ->
    {G, _} = new_group(Db),
    ok = application:stop(gatherseat_worker),
    ok = mysql:query(Db, <<"UPDATE group_booking SET deadline_at=NOW(6)-INTERVAL 1 SECOND WHERE id=?">>, [G]),
    {ok, _} = application:ensure_all_started(gatherseat_worker),
    wait(fun() ->
        {ok, #{status := Status}} = gw_db:load(G, 2),
        Status =:= <<"EXPIRED">>
    end),
    await_group_expiry(Channel, Queue, G, 30).

await_group_expiry(_Channel, _Queue, _Group, 0) -> error(no_worker_restart_expiry_event);
await_group_expiry(Channel, Queue, Group, Left) ->
    case next_event(Channel, Queue) of
        #{<<"group_id">> := Group, <<"status">> := <<"EXPIRED">>} -> ok;
        _ -> await_group_expiry(Channel, Queue, Group, Left - 1)
    end.
