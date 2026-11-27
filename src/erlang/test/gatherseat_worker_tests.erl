%% Tests of the whole supervision tree without RabbitMQ or MySQL: the connections are pointed at a closed
%% port, so every consumer keeps retrying, which is enough to check restart and the health report.
-module(gatherseat_worker_tests).
-include_lib("eunit/include/eunit.hrl").

worker_test_() ->
    {setup, fun start/0, fun stop/1,
     [{"one consumer per restaurant is started", fun consumers_started/0},
      {"a killed consumer is restarted with a new pid, the other one is untouched", fun restart_on_kill/0},
      {"each crash is counted and the dead pid is listed, the other consumer shows none", fun crashes_recorded/0},
      {"status reports expected, alive and ready workers and the node", fun status_report/0},
      {"GET /health answers with the JSON report (503 while nothing is ready)", fun http_health/0},
      {"unknown paths get 404", fun http_not_found/0}]}.

start() ->
    os:putenv("GATHERSEAT_AMQP_PORT", "1"),
    os:putenv("GATHERSEAT_DB_PORT", "1"),
    os:putenv("GATHERSEAT_HEALTH_PORT", "0"),
    os:putenv("GATHERSEAT_RESTAURANT_IDS", "1,2"),
    {ok, Pid} = gatherseat_worker:start_link(),
    Pid.

stop(Pid) ->
    unlink(Pid),
    Monitor = erlang:monitor(process, Pid),
    exit(Pid, shutdown),
    receive {'DOWN', Monitor, process, Pid, _} -> ok after 5000 -> error(did_not_stop) end.

consumers() ->
    [{Id, Pid} || {{consumer, Id}, Pid, worker, _} <- supervisor:which_children(gw_consumer_sup),
                  is_pid(Pid)].

consumers_started() ->
    ?assertMatch([{1, _}, {2, _}], lists:sort(consumers())).

restart_on_kill() ->
    Before = maps:from_list(consumers()),
    exit(maps:get(1, Before), kill),
    After = wait_for_new_pid(1, maps:get(1, Before), 50),
    ?assertNotEqual(maps:get(1, Before), maps:get(1, After)),
    ?assertEqual(maps:get(2, Before), maps:get(2, After)),
    ?assert(is_process_alive(maps:get(1, After))).

wait_for_new_pid(_Id, _Old, 0) -> error(consumer_was_not_restarted);
wait_for_new_pid(Id, Old, Tries) ->
    Current = maps:from_list(consumers()),
    case maps:get(Id, Current, undefined) of
        Pid when is_pid(Pid), Pid =/= Old, map_size(Current) =:= 2 -> Current;
        _ -> timer:sleep(100), wait_for_new_pid(Id, Old, Tries - 1)
    end.

%% Runs after restart_on_kill/0, which killed consumer 1 once. Kill it twice more and check the record.
crashes_recorded() ->
    #{1 := First} = gw_restart_log:snapshot(),
    ?assertEqual(1, maps:get(restarts, First)),
    [Killed1] = maps:get(crashed_pids, First),
    ?assertEqual(<<"killed">>, maps:get(reason, Killed1)),
    ?assertMatch(<<"<", _/binary>>, maps:get(pid, Killed1)),

    Pid1 = proplists:get_value(1, consumers()),
    exit(Pid1, kill),
    Pid2 = wait_for_pid_other_than(1, Pid1, 50),
    exit(Pid2, kill),
    wait_for_pid_other_than(1, Pid2, 50),
    wait_for_restarts(1, 3, 50),

    #{1 := After} = gw_restart_log:snapshot(),
    ?assertEqual(3, maps:get(restarts, After)),
    Pids = [maps:get(pid, E) || E <- maps:get(crashed_pids, After)],
    ?assertEqual(3, length(lists:usort(Pids))),
    ?assertEqual(list_to_binary(pid_to_list(Pid2)), hd(Pids)),   %% newest first
    ?assertNot(maps:is_key(2, gw_restart_log:snapshot())),

    Report = gatherseat_worker:status(),
    #{workers := #{restarts_total := 3, details := Details}} = Report,
    [One] = [D || D <- Details, maps:get(restaurant_id, D) =:= 1],
    [Two] = [D || D <- Details, maps:get(restaurant_id, D) =:= 2],
    ?assertEqual(3, maps:get(restarts, One)),
    ?assertEqual(3, length(maps:get(crashed_pids, One))),
    ?assertEqual(0, maps:get(restarts, Two)),
    ?assertEqual([], maps:get(crashed_pids, Two)),
    ?assertEqual(null, maps:get(last_restart_at, Two)).

wait_for_pid_other_than(Id, Old, 0) -> error({consumer_not_restarted, Id, Old});
wait_for_pid_other_than(Id, Old, Tries) ->
    case proplists:get_value(Id, consumers()) of
        Pid when is_pid(Pid), Pid =/= Old -> Pid;
        _ -> timer:sleep(100), wait_for_pid_other_than(Id, Old, Tries - 1)
    end.

wait_for_restarts(Id, _Count, 0) -> error({restart_not_recorded, Id});
wait_for_restarts(Id, Count, Tries) ->
    case maps:get(Id, gw_restart_log:snapshot(), #{}) of
        #{restarts := Count} -> ok;
        _ -> timer:sleep(100), wait_for_restarts(Id, Count, Tries - 1)
    end.

status_report() ->
    Status = gatherseat_worker:status(),
    ?assertEqual(<<"DOWN">>, maps:get(status, Status)),
    ?assert(lists:member(node(), maps:get(nodes, Status))),
    #{expected := 2, alive := 2, ready := 0, restarts_total := _, details := Details} = maps:get(workers, Status),
    ?assertEqual(2, length(Details)).

http_health() ->
    {Code, Body} = http_get("/health"),
    ?assertEqual(503, Code),
    Report = json:decode(Body),
    ?assertEqual(<<"DOWN">>, maps:get(<<"status">>, Report)),
    Workers = maps:get(<<"workers">>, Report),
    ?assertEqual(2, maps:get(<<"expected">>, Workers)),
    ?assert(is_integer(maps:get(<<"restarts_total">>, Workers))),
    [Detail | _] = maps:get(<<"details">>, Workers),
    ?assert(is_integer(maps:get(<<"restarts">>, Detail))),
    ?assert(is_list(maps:get(<<"crashed_pids">>, Detail))).

http_not_found() ->
    ?assertMatch({404, _}, http_get("/nope")).

http_get(Path) ->
    Port = wait_for_port(40),
    {ok, Socket} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]),
    ok = gen_tcp:send(Socket, ["GET ", Path, " HTTP/1.1\r\nHost: test\r\n\r\n"]),
    Response = recv_all(Socket, <<>>),
    [Head, Body] = binary:split(Response, <<"\r\n\r\n">>),
    <<"HTTP/1.1 ", Code:3/binary, _/binary>> = Head,
    {binary_to_integer(Code), Body}.

wait_for_port(0) -> error(health_port_not_open);
wait_for_port(Tries) ->
    case gw_health_http:port() of
        Port when is_integer(Port) -> Port;
        _ -> timer:sleep(100), wait_for_port(Tries - 1)
    end.

recv_all(Socket, Acc) ->
    case gen_tcp:recv(Socket, 0, 3000) of
        {ok, Data} -> recv_all(Socket, <<Acc/binary, Data/binary>>);
        {error, closed} -> gen_tcp:close(Socket), Acc
    end.
