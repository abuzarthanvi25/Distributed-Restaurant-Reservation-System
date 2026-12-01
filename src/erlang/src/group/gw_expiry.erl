%% Expires group holds whose deadline has passed (a gen_server, one per worker node).
%%
%% Deadlines live in MySQL (group_booking.deadline_at), not in this process, so nothing is lost when the worker
%% crashes or restarts: the first sweep after a restart finds every hold that expired in the meantime. Every
%% ?SWEEP_MS it asks the database for pending groups past their deadline and calls expire_group for each.
%% expire_group decides under the group row lock, so racing a confirmation, another sweeper (the standby worker)
%% or a repeat is safe: whoever loses gets NOOP.
%%
%% It has its own MySQL connection and reconnects on the next sweep after any database error.
-module(gw_expiry).
-behaviour(gen_server).

-export([start_link/0, child_spec/0, sweep/2, status/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(SWEEP_MS, 5000).

-record(st, {db, expired = 0, last_error}).

%% ---- API ----

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Child specification used by the main file (gatherseat_worker).
child_spec() ->
    #{id => ?MODULE,
      start => {?MODULE, start_link, []},
      restart => permanent,
      shutdown => 5000,
      type => worker}.

%% One sweep, with the database calls passed in (so it is unit tested without MySQL).
%%   ListFun    fun() -> {ok, [GroupId]} | {error, Reason}
%%   ExpireFun  fun(GroupId) -> {ok, #{<<"code">> := Code}} | {rejected, _} | {error, Reason}
%% Returns {ok, Expired} with the number of groups this sweep expired, or {error, Reason} at the first database
%% error (the rest is left for the next sweep).
-spec sweep(fun(() -> term()), fun((integer()) -> term())) -> {ok, non_neg_integer()} | {error, term()}.
sweep(ListFun, ExpireFun) ->
    case ListFun() of
        {ok, Ids} -> expire_all(Ids, ExpireFun, 0);
        {error, Reason} -> {error, Reason};
        Other -> {error, {unexpected, Other}}
    end.

expire_all([], _ExpireFun, Count) ->
    {ok, Count};
expire_all([Id | Rest], ExpireFun, Count) ->
    case ExpireFun(Id) of
        {ok, #{<<"code">> := <<"GROUP_EXPIRED">>}} -> expire_all(Rest, ExpireFun, Count + 1);
        {ok, _Noop} -> expire_all(Rest, ExpireFun, Count);
        {rejected, _Message} -> expire_all(Rest, ExpireFun, Count);
        {error, Reason} -> {error, Reason}
    end.

%% Number of groups expired since this process started, or `unresponsive`.
status() ->
    try gen_server:call(?MODULE, status, 1000)
    catch exit:_ -> unresponsive
    end.

%% ---- gen_server ----

init([]) ->
    process_flag(trap_exit, true),
    %% First sweep right away: holds that expired while the worker was down are released at once.
    self() ! sweep,
    {ok, #st{}}.

handle_call(status, _From, #st{expired = Expired, last_error = Error} = State) ->
    {reply, #{expired => Expired, last_error => Error}, State};
handle_call(_Request, _From, State) ->
    {reply, ignored, State}.

handle_cast(_Message, State) ->
    {noreply, State}.

handle_info(sweep, State) ->
    erlang:send_after(?SWEEP_MS, self(), sweep),
    {noreply, run_sweep(ensure_connected(State))};

handle_info({'EXIT', Db, _Reason}, #st{db = Db} = State) ->
    {noreply, State#st{db = undefined}};
handle_info({'EXIT', _Other, _Reason}, State) ->
    {noreply, State};

handle_info(_Message, State) ->
    {noreply, State}.

terminate(_Reason, #st{db = Db}) when is_pid(Db) ->
    catch mysql:stop(Db),
    ok;
terminate(_Reason, _State) ->
    ok.

%% ---- internals ----

ensure_connected(#st{db = Db} = State) when is_pid(Db) ->
    State;
ensure_connected(State) ->
    case gw_db:connect() of
        {ok, Db} -> State#st{db = Db};
        {error, Reason} -> State#st{last_error = {connect, Reason}}
    end.

run_sweep(#st{db = undefined} = State) ->
    State;
run_sweep(#st{db = Db, expired = Expired} = State) ->
    case sweep(fun() -> gw_db:expired_group_ids(Db) end,
               fun(Id) -> gw_db:expire_group(Db, Id) end) of
        {ok, Count} ->
            Count > 0 andalso logger:info("expired ~p group hold(s)", [Count]),
            State#st{expired = Expired + Count, last_error = undefined};
        {error, Reason} ->
            logger:warning("group expiry sweep failed: ~p; reconnecting on the next sweep", [Reason]),
            catch mysql:stop(Db),
            State#st{db = undefined, last_error = Reason}
    end.
