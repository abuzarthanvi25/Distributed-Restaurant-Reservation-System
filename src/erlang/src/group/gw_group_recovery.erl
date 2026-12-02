%% Reconstruct pending groups after a VM restart and retry scans after DB outages.
-module(gw_group_recovery).
-behaviour(gen_server).
-export([child_spec/0, start_link/0, start_link/1, init/1, handle_info/2, handle_call/3, handle_cast/2]).
child_spec() -> #{id => ?MODULE, start => {?MODULE, start_link, []}}.
start_link() -> start_link(gw_db).
start_link(Store) -> gen_server:start_link({local, ?MODULE}, ?MODULE, Store, []).
init(Store) ->
    process_flag(trap_exit, true),
    self() ! scan,
    {ok, Store}.
handle_info(scan, State) ->
    lists:foreach(fun(Restaurant) -> recover(Restaurant, State) end, gw_config:restaurant_ids()),
    erlang:send_after(5000, self(), scan),
    {noreply, State};
handle_info(_Other, State) -> {noreply, State}.
handle_call(_Request, _From, State) -> {reply, ok, State}.
handle_cast(_Message, State) -> {noreply, State}.

recover(Restaurant, Store) ->
    case Store:pending(Restaurant) of
        {ok, Ids} ->
            lists:foreach(fun(Id) -> gw_group_sup:ensure(Id, Restaurant, Store) end, Ids);
        {error, Reason} ->
            logger:warning("restaurant ~p group recovery deferred: ~p", [Restaurant, Reason])
    end.
