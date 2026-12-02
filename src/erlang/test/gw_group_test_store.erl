%% Transactional in-memory test double. Survives group-process restarts, but
%% deliberately makes no claim to validate MySQL locking or crash durability.
-module(gw_group_test_store).
-behaviour(gen_server).
-export([start_link/1, execute/1, load/2, expire/2, pending/1, snapshot/0, fail/1]).
-export([init/1, handle_call/3, handle_cast/2]).
start_link(Ms) -> gen_server:start_link({local, ?MODULE}, ?MODULE, Ms, []).
execute(C) -> gen_server:call(?MODULE, {execute, C}).
load(Id, Restaurant) -> gen_server:call(?MODULE, {load, Id, Restaurant}).
expire(Id, Restaurant) -> gen_server:call(?MODULE, {expire, Id, Restaurant}).
pending(_Restaurant) -> gen_server:call(?MODULE, pending).
snapshot() -> gen_server:call(?MODULE, snapshot).
fail(Value) -> gen_server:call(?MODULE, {fail, Value}).
init(Ms) ->
    {ok, #{status => <<"PENDING">>, deadline => erlang:monotonic_time(millisecond) + Ms,
           accepted => [1], confirmed => 0, requests => #{}, failed => false}}.
handle_call(snapshot, _From, S) -> {reply, S, S};
handle_call({fail, V}, _From, S) -> {reply, ok, S#{failed => V}};
handle_call(_Request, _From, #{failed := true} = S) -> {reply, {error, database_down}, S};
handle_call({load, 1, 1}, _From, S) ->
    {reply, {ok, #{status => maps:get(status, S), remaining_ms => remaining(S)}}, S};
handle_call({load, _, _}, _From, S) -> {reply, {error, not_found}, S};
handle_call(pending, _From, S) ->
    Ids = case maps:get(status, S) of <<"PENDING">> -> [1]; _ -> [] end,
    {reply, {ok, Ids}, S};
handle_call({expire, 1, 1}, _From, S) ->
    Next = expire_if_due(S),
    {reply, {ok, #{<<"code">> => maps:get(status, Next)}}, Next};
handle_call({execute, C}, _From, S) ->
    Id = maps:get(<<"request_id">>, C),
    Requests = maps:get(requests, S),
    case maps:find(Id, Requests) of
        {ok, {C, Reply}} -> {reply, {ok, Reply}, S};
        {ok, _} -> {reply, {rejected, <<"Request ID reused">>}, S};
        error ->
            {Reply, Next} = apply_command(C, expire_if_due(S)),
            {reply, {ok, Reply}, Next#{requests => Requests#{Id => {C, Reply}}}}
    end.
handle_cast(_Message, S) -> {noreply, S}.
remaining(S) -> max(0, maps:get(deadline, S) - erlang:monotonic_time(millisecond)).
expire_if_due(#{status := <<"PENDING">>} = S) ->
    case remaining(S) of 0 -> S#{status => <<"EXPIRED">>}; _ -> S end;
expire_if_due(S) -> S.
result(Code) -> #{<<"code">> => Code, <<"group_id">> => 1}.
apply_command(#{<<"operation">> := <<"group_create">>}, S) -> {result(<<"GROUP_CREATED">>), S};
apply_command(#{<<"actor_id">> := Actor}, S) when Actor =/= 1, Actor =/= 2 ->
    {result(<<"NOT_INVITED">>), S};
apply_command(_C, #{status := <<"EXPIRED">>} = S) -> {result(<<"GROUP_EXPIRED">>), S};
apply_command(_C, #{status := Status} = S) when Status =/= <<"PENDING">> ->
    {result(<<"GROUP_CLOSED">>), S};
apply_command(#{<<"operation">> := <<"group_cancel">>, <<"actor_id">> := 2}, S) ->
    {result(<<"NOT_ORGANIZER">>), S};
apply_command(#{<<"operation">> := <<"group_cancel">>}, S) ->
    {result(<<"GROUP_CANCELLED">>), S#{status => <<"CANCELLED">>}};
apply_command(#{<<"response">> := <<"decline">>}, S) ->
    {result(<<"RESPONDED">>), S#{status => <<"CANCELLED">>}};
apply_command(#{<<"response">> := <<"accept">>, <<"actor_id">> := Actor}, S) ->
    Accepted = lists:usort([Actor | maps:get(accepted, S)]),
    case Accepted of
        [1, 2] ->
            {result(<<"GROUP_CONFIRMED">>),
             S#{accepted => Accepted, status => <<"CONFIRMED">>, confirmed => maps:get(confirmed, S) + 1}};
        _ -> {result(<<"RESPONDED">>), S#{accepted => Accepted}}
    end;
apply_command(_C, S) -> {result(<<"REJECTED">>), S}.
