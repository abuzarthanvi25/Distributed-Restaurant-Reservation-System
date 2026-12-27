%% Offline regression tests for gw_outbox resource cleanup under repeated RabbitMQ failures.
-module(gw_outbox_tests).
-include_lib("eunit/include/eunit.hrl").

%% Minimal state tuple matching gw_outbox's #st record layout: {st, db, conn, chan, published, last_error}
empty_state() -> {st, undefined, undefined, undefined, 0, undefined}.

new_tracker() ->
    ets:new(outbox_leak_tracker, [set, public]).

spawn_dummy_resource(Tracker, Kind) ->
    Pid = spawn_link(fun() ->
        receive stop -> ok end
    end),
    ets:insert(Tracker, {{Kind, Pid}, open}),
    Pid.

close_dummy_resource(Tracker, Kind, Pid) ->
    case is_process_alive(Pid) of
        true ->
            Pid ! stop,
            wait_dead(Pid, 50);
        false ->
            ok
    end,
    ets:insert(Tracker, {{Kind, Pid}, closed}),
    ok.

wait_dead(_Pid, 0) -> ok;
wait_dead(Pid, N) ->
    case is_process_alive(Pid) of
        false -> ok;
        true -> timer:sleep(2), wait_dead(Pid, N - 1)
    end.

counts(Tracker, Kind) ->
    Entries = ets:match_object(Tracker, {{Kind, '_'}, '_'}),
    Open = [P || {{_, P}, open} <- Entries],
    Closed = [P || {{_, P}, closed} <- Entries],
    Alive = [P || {{_, P}, _} <- Entries, is_process_alive(P)],
    #{total => length(Entries), open => length(Open), closed => length(Closed), alive => length(Alive)}.

base_deps(Tracker, Overrides) ->
    Base = #{
        db_connect => fun() -> {ok, spawn_dummy_resource(Tracker, db)} end,
        db_close => fun(Pid) -> close_dummy_resource(Tracker, db, Pid) end,
        amqp_start => fun() -> {ok, spawn_dummy_resource(Tracker, amqp)} end,
        amqp_close => fun(Pid) -> close_dummy_resource(Tracker, amqp, Pid) end,
        open_channel => fun(_Conn) -> {ok, spawn_dummy_resource(Tracker, chan)} end,
        setup_channel => fun(_Chan) -> ok end
    },
    maps:merge(Base, Overrides).

repeated_amqp_econnrefused_closes_every_mysql_connection_test() ->
    process_flag(trap_exit, true),
    Tracker = new_tracker(),
    try
        Deps = base_deps(Tracker, #{amqp_start => fun() -> {error, econnrefused} end}),
        %% Simulate 50 consecutive poll retries while RabbitMQ is stopped (previously leaked 50 DB conns!)
        lists:foreach(fun(_) ->
            ?assertError({amqp_connect, {error, econnrefused}},
                         gw_outbox:connect_with(empty_state(), Deps))
        end, lists:seq(1, 50)),
        ?assertEqual(#{total => 50, open => 0, closed => 50, alive => 0}, counts(Tracker, db)),
        ?assertEqual(#{total => 0, open => 0, closed => 0, alive => 0}, counts(Tracker, amqp))
    after
        ets:delete(Tracker)
    end.

repeated_amqp_exception_closes_every_mysql_connection_test() ->
    process_flag(trap_exit, true),
    Tracker = new_tracker(),
    try
        Deps = base_deps(Tracker, #{amqp_start => fun() -> error(broker_socket_closed) end}),
        lists:foreach(fun(_) ->
            ?assertError(broker_socket_closed, gw_outbox:connect_with(empty_state(), Deps))
        end, lists:seq(1, 20)),
        ?assertEqual(#{total => 20, open => 0, closed => 20, alive => 0}, counts(Tracker, db))
    after
        ets:delete(Tracker)
    end.

channel_open_and_setup_failures_close_both_amqp_and_mysql_test() ->
    process_flag(trap_exit, true),
    Tracker = new_tracker(),
    try
        DepsOpenFail = base_deps(Tracker, #{open_channel => fun(_) -> {error, closing} end}),
        lists:foreach(fun(_) ->
            ?assertError({badmatch, {error, closing}}, gw_outbox:connect_with(empty_state(), DepsOpenFail))
        end, lists:seq(1, 15)),

        DepsSetupFail = base_deps(Tracker, #{setup_channel => fun(_) -> error(exchange_declare_failed) end}),
        lists:foreach(fun(_) ->
            ?assertError(exchange_declare_failed, gw_outbox:connect_with(empty_state(), DepsSetupFail))
        end, lists:seq(1, 15)),

        ?assertEqual(#{total => 30, open => 0, closed => 30, alive => 0}, counts(Tracker, db)),
        ?assertEqual(#{total => 30, open => 0, closed => 30, alive => 0}, counts(Tracker, amqp))
    after
        ets:delete(Tracker)
    end.

repeated_outage_then_recovery_keeps_connections_bounded_to_one_test() ->
    process_flag(trap_exit, true),
    Tracker = new_tracker(),
    try
        FailDeps = base_deps(Tracker, #{amqp_start => fun() -> {error, econnrefused} end}),
        lists:foreach(fun(_) ->
            ?assertError({amqp_connect, {error, econnrefused}},
                         gw_outbox:connect_with(empty_state(), FailDeps))
        end, lists:seq(1, 25)),
        ?assertEqual(#{total => 25, open => 0, closed => 25, alive => 0}, counts(Tracker, db)),

        %% Broker recovers -> exactly 1 live DB connection and 1 live AMQP connection
        OkDeps = base_deps(Tracker, #{}),
        Connected = gw_outbox:connect_with(empty_state(), OkDeps),
        ?assertEqual(#{total => 26, open => 1, closed => 25, alive => 1}, counts(Tracker, db)),
        ?assertEqual(#{total => 1, open => 1, closed => 0, alive => 1}, counts(Tracker, amqp)),

        %% Clean teardown drops active connections back to 0
        _Cleared = gw_outbox:teardown_with(Connected, OkDeps),
        ?assertEqual(#{total => 26, open => 0, closed => 26, alive => 0}, counts(Tracker, db)),
        ?assertEqual(#{total => 1, open => 0, closed => 1, alive => 0}, counts(Tracker, amqp))
    after
        ets:delete(Tracker)
    end.
