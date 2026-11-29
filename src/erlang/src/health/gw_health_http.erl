%% A tiny HTTP server (plain gen_tcp, no extra dependency) that answers GET /health with the report built
%% by gw_health. Status code: 200 for UP and DEGRADED, 503 for DOWN. Any other request gets 404.
%% It keeps retrying to bind its port, so a busy port never stops the consumers from starting.
-module(gw_health_http).
-behaviour(gen_server).

-export([start_link/0, child_spec/0, port/0]).
-export([init/1, handle_continue/2, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(RETRY_MS, 2000).

-record(st, {listen, acceptor}).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Child specification used by the main file (gatherseat_worker).
child_spec() ->
    #{id => ?MODULE,
      start => {?MODULE, start_link, []},
      restart => permanent,
      shutdown => 5000,
      type => worker}.

%% The port actually bound (useful when configured as 0), or undefined while not listening.
port() ->
    try gen_server:call(?MODULE, port, 1000)
    catch exit:_ -> undefined
    end.

%% ---- gen_server ----

init([]) ->
    process_flag(trap_exit, true),
    {ok, #st{}, {continue, listen}}.

handle_continue(listen, State) ->
    listen(State).

handle_call(port, _From, #st{listen = undefined} = State) ->
    {reply, undefined, State};
handle_call(port, _From, #st{listen = Listen} = State) ->
    {ok, Port} = inet:port(Listen),
    {reply, Port, State};
handle_call(_Request, _From, State) ->
    {reply, ignored, State}.

handle_cast(_Message, State) ->
    {noreply, State}.

handle_info(listen, State) ->
    listen(State);
handle_info({'EXIT', Acceptor, _Reason}, #st{acceptor = Acceptor, listen = Listen} = State)
  when Listen =/= undefined ->
    {noreply, State#st{acceptor = spawn_link(fun() -> accept_loop(Listen) end)}};
handle_info(_Other, State) ->
    {noreply, State}.

terminate(_Reason, #st{listen = Listen}) when Listen =/= undefined ->
    gen_tcp:close(Listen),
    ok;
terminate(_Reason, _State) ->
    ok.

%% ---- internals ----

listen(State) ->
    Options = [binary, {active, false}, {reuseaddr, true}, {packet, http_bin},
               {ip, {0, 0, 0, 0}}, {backlog, 32}],
    case gen_tcp:listen(gw_config:health_port(), Options) of
        {ok, Listen} ->
            {ok, Port} = inet:port(Listen),
            logger:info("health endpoint listening on port ~p", [Port]),
            Acceptor = spawn_link(fun() -> accept_loop(Listen) end),
            {noreply, State#st{listen = Listen, acceptor = Acceptor}};
        {error, Reason} ->
            logger:warning("health endpoint cannot listen: ~p; retrying in ~p ms", [Reason, ?RETRY_MS]),
            erlang:send_after(?RETRY_MS, self(), listen),
            {noreply, State}
    end.

accept_loop(Listen) ->
    case gen_tcp:accept(Listen) of
        {ok, Socket} ->
            Handler = spawn(fun() -> receive go -> serve(Socket) end end),
            ok = gen_tcp:controlling_process(Socket, Handler),
            Handler ! go,
            accept_loop(Listen);
        {error, closed} ->
            ok;
        {error, _Other} ->
            timer:sleep(100),
            accept_loop(Listen)
    end.

serve(Socket) ->
    try handle(Socket) catch _:_ -> ok end,
    gen_tcp:close(Socket).

handle(Socket) ->
    case gen_tcp:recv(Socket, 0, 3000) of
        {ok, {http_request, Method, {abs_path, Path}, _Version}} ->
            drain_headers(Socket),
            [Route | _] = binary:split(Path, <<"?">>),
            respond(Socket, Method, Route);
        _ ->
            ok
    end.

drain_headers(Socket) ->
    case gen_tcp:recv(Socket, 0, 3000) of
        {ok, http_eoh} -> ok;
        {ok, {http_header, _, _, _, _}} -> drain_headers(Socket);
        _ -> ok
    end.

respond(Socket, 'GET', <<"/health">>) ->
    Status = gw_health:status(),
    Code = case maps:get(status, Status) of
               <<"DOWN">> -> 503;
               _ -> 200
           end,
    send(Socket, Code, gw_health:json(Status));
respond(Socket, _Method, _Route) ->
    send(Socket, 404, <<"{\"error\":\"not found\"}">>).

send(Socket, Code, Body) ->
    Head = io_lib:format("HTTP/1.1 ~p ~s\r\nContent-Type: application/json\r\n"
                         "Content-Length: ~p\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
                         [Code, reason(Code), byte_size(Body)]),
    gen_tcp:send(Socket, [Head, Body]).

reason(200) -> "OK";
reason(404) -> "Not Found";
reason(503) -> "Service Unavailable".
