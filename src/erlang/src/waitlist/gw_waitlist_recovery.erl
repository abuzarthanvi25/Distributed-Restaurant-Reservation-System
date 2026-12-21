%% Recover expired offers immediately on startup, then scan periodically.
%% Either worker may expire an offer: SQL rechecks status and deadline under locks
%% and performs the next FIFO promotion in the same transaction.
-module(gw_waitlist_recovery).
-behaviour(gen_server).
-export([child_spec/0, start_link/0, init/1, handle_info/2, handle_call/3, handle_cast/2, scan/3]).

child_spec() -> #{id => ?MODULE, start => {?MODULE, start_link, []}}.
start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).
init([]) ->
    process_flag(trap_exit, true),
    self() ! scan,
    {ok, #{}}.
handle_info(scan, State) ->
    scan(gw_config:restaurant_ids(), fun gw_db:waitlist_due/1, fun gw_db:waitlist_expire/2),
    erlang:send_after(5000, self(), scan),
    {noreply, State};
handle_info(_, State) -> {noreply, State}.
handle_call(_, _From, State) -> {reply, unsupported, State}.
handle_cast(_, State) -> {noreply, State}.

scan(Restaurants, Due, Expire) ->
    lists:foreach(fun(Restaurant) ->
        case safely(fun() -> Due(Restaurant) end) of
            {ok, Offers} when is_list(Offers) ->
                lists:foreach(fun(Offer) ->
                    case safely(fun() -> Expire(Offer, Restaurant) end) of
                        {ok, #{<<"code">> := _}} -> ok;
                        Error -> logger:warning("waitlist offer ~p expiry deferred: ~p", [Offer, Error])
                    end
                end, Offers);
            Error -> logger:warning("restaurant ~p waitlist scan deferred: ~p", [Restaurant, Error])
        end
    end, Restaurants).
safely(Fun) ->
    try Fun() catch Class:Reason -> {error, {Class, Reason}} end.
