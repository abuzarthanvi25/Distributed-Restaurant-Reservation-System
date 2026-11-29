-module(gw_crash_recovery_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("amqp_client/include/amqp_client.hrl").

%% Run by itself against an isolated, seeded GatherSeat stack.
crash_after_commit_test_() ->
    case os:getenv("GATHERSEAT_RUN_CRASH_TEST") of
        "1" -> {"booking survives a consumer crash after commit", {timeout, 35, fun crash_after_commit/0}};
        _ -> []
    end.

crash_after_commit() ->
    RequestId = <<"crash-test-", (binary:encode_hex(crypto:strong_rand_bytes(12)))/binary>>,
    _ = application:load(gatherseat_worker),
    ok = application:set_env(gatherseat_worker, test_before_reply, pause_after_commit(self(), RequestId)),
    try
        {ok, _} = application:ensure_all_started(gatherseat_worker),
        {ok, Db} = gw_db:connect(),
        try
            Slot = new_slot(Db),
            try
                verify_crash_recovery(Db, Slot, RequestId)
            after
                application:stop(gatherseat_worker),
                delete_fixture(Db, Slot, RequestId)
            end
        after
            mysql:stop(Db)
        end
    after
        application:stop(gatherseat_worker),
        application:unset_env(gatherseat_worker, test_before_reply)
    end.

pause_after_commit(TestPid, RequestId) ->
    fun
        (#{<<"request_id">> := Id, <<"code">> := <<"CONFIRMED">>} = Reply, Redelivered)
                when Id =:= RequestId ->
            TestPid ! {before_reply, self(), Redelivered, Reply},
            case Redelivered of
                false -> receive after 10000 -> error(test_did_not_kill_consumer) end;
                true -> ok
            end;
        (_, _) -> ok
    end.

verify_crash_recovery(Db, Slot, RequestId) ->
    wait_until_ready(100),
    {ok, Connection} = amqp_connection:start(gw_config:amqp_params()),
    try
        {ok, Channel} = amqp_connection:open_channel(Connection),
        #'queue.declare_ok'{queue = ReplyQueue} = amqp_channel:call(Channel,
            #'queue.declare'{exclusive = true, auto_delete = true}),
        Command = #{
            <<"request_id">> => RequestId, <<"operation">> => <<"book">>,
            <<"actor_id">> => 1, <<"restaurant_id">> => 2,
            <<"slot_id">> => Slot, <<"guests">> => 2
        },
        %% Publish exactly once. A second handling must come from broker redelivery.
        amqp_channel:call(Channel, #'basic.publish'{exchange = gw_config:exchange(),
            routing_key = gw_config:routing_key(2), mandatory = true},
            #amqp_msg{props = #'P_basic'{reply_to = ReplyQueue, correlation_id = RequestId, delivery_mode = 2},
                      payload = iolist_to_binary(json:encode(Command))}),

        {OriginalPid, OriginalReply} = wait_for_processing(false),
        ?assertEqual(OriginalPid, whereis(gw_consumer:name(2))),
        ?assertEqual(#'basic.get_empty'{}, get_reply(Channel, ReplyQueue)),
        Reservation = maps:get(<<"reservation_id">>, OriginalReply),
        ?assertEqual([[Reservation, Reservation]], stored_booking(Db, Slot)),

        Monitor = monitor(process, OriginalPid),
        exit(OriginalPid, kill),
        receive
            {'DOWN', Monitor, process, OriginalPid, killed} -> ok
        after 2000 -> error(original_consumer_did_not_stop)
        end,

        {ReplacementPid, Replay} = wait_for_processing(true),
        ?assertNotEqual(OriginalPid, ReplacementPid),
        ?assertEqual(ReplacementPid, whereis(gw_consumer:name(2))),
        ?assertEqual(OriginalReply, Replay),
        ?assertEqual(OriginalReply, await_reply(Channel, ReplyQueue, RequestId, 100)),
        ?assertEqual([[Reservation, Reservation]], stored_booking(Db, Slot))
    after
        amqp_connection:close(Connection)
    end.

wait_for_processing(Redelivered) ->
    receive
        {before_reply, Pid, Redelivered, Reply} -> {Pid, Reply}
    after 8000 -> error({expected_booking_processing, Redelivered})
    end.

wait_until_ready(0) -> error(consumer_not_ready);
wait_until_ready(Tries) ->
    case gw_consumer:status(2) of
        #{amqp_connected := true, db_connected := true, consuming := true} -> ok;
        _ -> timer:sleep(50), wait_until_ready(Tries - 1)
    end.

get_reply(Channel, Queue) ->
    amqp_channel:call(Channel, #'basic.get'{queue = Queue, no_ack = true}).

await_reply(_, _, _, 0) -> error(no_redelivery_reply);
await_reply(Channel, Queue, CorrelationId, Tries) ->
    case get_reply(Channel, Queue) of
        #'basic.get_empty'{} ->
            timer:sleep(50),
            await_reply(Channel, Queue, CorrelationId, Tries - 1);
        {#'basic.get_ok'{}, #amqp_msg{props = #'P_basic'{correlation_id = CorrelationId}, payload = Body}} ->
            json:decode(Body)
    end.

new_slot(Db) ->
    ok = mysql:query(Db, <<"INSERT INTO dining_slot (starts_at, ends_at) "
                           "VALUES (UTC_TIMESTAMP() + INTERVAL 1 YEAR, "
                           "UTC_TIMESTAMP() + INTERVAL 1 YEAR + INTERVAL 2 HOUR)">>),
    Slot = mysql:insert_id(Db),
    ok = mysql:query(Db, <<"INSERT INTO restaurant_slot (restaurant_id, slot_id) VALUES (2, ?)">>, [Slot]),
    Slot.

stored_booking(Db, Slot) ->
    {ok, _, Rows} = mysql:query(Db,
        <<"SELECT r.id, a.reservation_id FROM reservation r "
          "LEFT JOIN table_allocation a ON a.reservation_id = r.id WHERE r.customer_id = 1 AND r.slot_id = ?">>, [Slot]),
    Rows.

delete_fixture(Db, Slot, RequestId) ->
    ok = mysql:query(Db, <<"DELETE FROM command_result WHERE request_id = ?">>, [RequestId]),
    ok = mysql:query(Db, <<"DELETE a FROM table_allocation a JOIN reservation r ON r.id = a.reservation_id "
                           "WHERE r.request_id = ?">>, [RequestId]),
    ok = mysql:query(Db, <<"DELETE FROM reservation WHERE request_id = ?">>, [RequestId]),
    ok = mysql:query(Db, <<"DELETE FROM restaurant_slot WHERE restaurant_id = 2 AND slot_id = ?">>, [Slot]),
    ok = mysql:query(Db, <<"DELETE FROM dining_slot WHERE id = ?">>, [Slot]).
