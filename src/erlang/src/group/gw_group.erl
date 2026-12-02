%% One recoverable state machine per group. SQL decides membership, deadlines and
%% allocations atomically. Timers only prompt SQL to check the persisted deadline.
-module(gw_group).
-behaviour(gen_statem).
-export([start_link/3, command/2]).
-export([init/1, callback_mode/0, handle_event/4, terminate/3]).

start_link(Id, Restaurant, Store) ->
    gen_statem:start_link(?MODULE, {Id, Restaurant, Store}, []).

command(Pid, Command) -> gen_statem:call(Pid, {command, Command}, 15000).
callback_mode() -> handle_event_function.

init({Id, Restaurant, Store}) ->
    process_flag(trap_exit, true),
    {ok, restoring, #{id => Id, restaurant => Restaurant, store => Store},
     [{next_event, internal, reload}]}.

handle_event(internal, reload, _State, Data) -> reload(Data, []);
handle_event(state_timeout, reload, _State, Data) -> reload(Data, []);
handle_event(state_timeout, expire, pending, Data) ->
    Store = maps:get(store, Data),
    case Store:expire(maps:get(id, Data), maps:get(restaurant, Data)) of
        {ok, _} -> reload(Data, []);
        {error, Reason} ->
            logger:warning("group ~p expiry deferred: ~p", [maps:get(id, Data), Reason]),
            {keep_state_and_data, [{state_timeout, 1000, expire}]}
    end;
handle_event(state_timeout, retire, closed, Data) -> {stop, normal, Data};
handle_event({call, From}, {command, _Command}, restoring, _Data) ->
    {keep_state_and_data, [{reply, From, {retry, group_restoring}}]};
handle_event({call, From}, {command, Command}, _State, Data) ->
    Store = maps:get(store, Data),
    %% Even terminal or repeated commands go to SQL for authorization and replay.
    case Store:execute(Command) of
        {ok, Reply} ->
            Result = Reply#{<<"request_id">> => maps:get(<<"request_id">>, Command)},
            reload(Data, [{reply, From, {reply, Result}}]);
        {rejected, Message} ->
            Reply = #{<<"request_id">> => maps:get(<<"request_id">>, Command),
                      <<"code">> => <<"REJECTED">>, <<"message">> => Message},
            reload(Data, [{reply, From, {reply, Reply}}]);
        {error, Reason} ->
            {keep_state_and_data, [{reply, From, {retry, Reason}}]}
    end;
handle_event({call, From}, _Other, _State, _Data) ->
    {keep_state_and_data, [{reply, From, {retry, unsupported_call}}]};
handle_event(_Type, _Event, _State, _Data) -> keep_state_and_data.

reload(#{store := Store, id := Id, restaurant := Restaurant} = Data, Actions) ->
    case Store:load(Id, Restaurant) of
        {ok, #{status := <<"PENDING">>, remaining_ms := Remaining}} ->
            %% Re-enter the state even for an unchanged status to re-arm its timer.
            {next_state, pending, Data,
             Actions ++ [{state_timeout, max(0, Remaining), expire}]};
        {ok, #{status := Status}} when Status =:= <<"CONFIRMED">>;
                                           Status =:= <<"CANCELLED">>;
                                           Status =:= <<"EXPIRED">> ->
            {next_state, closed, Data, Actions ++ [{state_timeout, 60000, retire}]};
        {error, not_found} ->
            {next_state, closed, Data, Actions ++ [{state_timeout, 60000, retire}]};
        Error ->
            logger:warning("group ~p reload deferred: ~p", [Id, Error]),
            {next_state, restoring, Data, Actions ++ [{state_timeout, 1000, reload}]}
    end.

terminate(_Reason, _State, _Data) -> ok.
