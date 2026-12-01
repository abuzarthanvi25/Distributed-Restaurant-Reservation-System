%% Expiry of group holds: STUB (a gen_server that stays idle).
%%
%% It keeps its place under the top supervisor (see gatherseat_worker), so nothing else changes when it is
%% implemented. It holds no database connection and sweeps nothing.
%%
%% To implement: deadlines live in MySQL (group_booking.deadline_at), not in this process, so a restart loses
%% nothing. On start and every few seconds, ask the database for pending groups past their deadline
%% (gw_db:expired_group_ids/1) and call gw_db:expire_group/2 for each. expire_group decides under the group row
%% lock, so racing a confirmation, the standby worker or a repeat is safe: whoever loses gets NOOP. Keep sweep/2
%% pure (database calls passed in) so it is unit tested without MySQL, and reconnect on the next sweep after a
%% database error. The previous implementation and its tests are in git history:
%%   git show cdbf7b3:src/erlang/src/group/gw_expiry.erl
-module(gw_expiry).
-behaviour(gen_server).

-export([start_link/0, child_spec/0, sweep/2, status/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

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

%% One sweep, with the database calls passed in. The stub does nothing and reports that it expired no group.
%%   ListFun    fun() -> {ok, [GroupId]} | {error, Reason}
%%   ExpireFun  fun(GroupId) -> {ok, #{<<"code">> := Code}} | {rejected, _} | {error, Reason}
-spec sweep(fun(() -> term()), fun((integer()) -> term())) -> {ok, non_neg_integer()} | {error, term()}.
sweep(_ListFun, _ExpireFun) ->
    {ok, 0}.

%% Number of groups expired since this process started (always 0 in the stub), or `unresponsive`.
status() ->
    try gen_server:call(?MODULE, status, 1000)
    catch exit:_ -> unresponsive
    end.

%% ---- gen_server ----

init([]) ->
    {ok, #{expired => 0, last_error => undefined}}.

handle_call(status, _From, State) ->
    {reply, State, State};
handle_call(_Request, _From, State) ->
    {reply, ignored, State}.

handle_cast(_Message, State) ->
    {noreply, State}.

handle_info(_Message, State) ->
    {noreply, State}.
