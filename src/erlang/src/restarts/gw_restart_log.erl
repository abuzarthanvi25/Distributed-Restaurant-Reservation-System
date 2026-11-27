%% Remembers when a consumer crashed.
%%
%% A consumer that is killed cannot write down its own death, so each consumer registers itself here with
%% watch/2 and this process monitors it. When the consumer exits for any reason other than a normal
%% shutdown, the exit is recorded: how many times that restaurant's consumer has crashed, and the last
%% ?MAX_HISTORY dead processes (pid, exit reason, when it started, when it died, how long it lived).
%% The supervisor restarts the consumer itself; this module only keeps the record, which gw_health reports.
%%
%% The record is kept in memory only: it is lost when the Erlang VM restarts.
-module(gw_restart_log).
-behaviour(gen_server).

-export([start_link/0, child_spec/0, watch/2, snapshot/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(MAX_HISTORY, 20).

%% watched: MonitorRef => {RestaurantId, Pid, StartedAtSeconds}
%% stats:   RestaurantId => #{restarts, last_restart_at, history}
-record(st, {watched = #{}, stats = #{}}).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Child specification used by the main file (gatherseat_worker).
child_spec() ->
    #{id => ?MODULE,
      start => {?MODULE, start_link, []},
      restart => permanent,
      shutdown => 5000,
      type => worker}.

%% Called by a consumer when it starts. Safe to call even if this process is not running.
watch(RestaurantId, Pid) ->
    gen_server:cast(?MODULE, {watch, RestaurantId, Pid, erlang:system_time(second)}).

%% RestaurantId => #{restarts, last_restart_at, crashed_pids}, newest crash first.
%% Restaurants that never crashed are absent. Returns #{} if this process does not answer.
snapshot() ->
    try gen_server:call(?MODULE, snapshot, 1000)
    catch exit:_ -> #{}
    end.

%% ---- gen_server ----

init([]) ->
    {ok, #st{}}.

handle_call(snapshot, _From, #st{stats = Stats} = State) ->
    {reply, maps:map(fun(_Id, Stat) -> public(Stat) end, Stats), State};
handle_call(_Request, _From, State) ->
    {reply, ignored, State}.

handle_cast({watch, RestaurantId, Pid, StartedAt}, #st{watched = Watched} = State) ->
    Ref = erlang:monitor(process, Pid),
    {noreply, State#st{watched = maps:put(Ref, {RestaurantId, Pid, StartedAt}, Watched)}};
handle_cast(_Message, State) ->
    {noreply, State}.

handle_info({'DOWN', Ref, process, _Pid, Reason}, #st{watched = Watched, stats = Stats} = State) ->
    case maps:take(Ref, Watched) of
        {{RestaurantId, Pid, StartedAt}, Rest} ->
            case orderly(Reason) of
                true ->
                    {noreply, State#st{watched = Rest}};
                false ->
                    Now = erlang:system_time(second),
                    Entry = #{pid => list_to_binary(pid_to_list(Pid)),
                              reason => describe(Reason),
                              started_at => rfc3339(StartedAt),
                              died_at => rfc3339(Now),
                              uptime_seconds => Now - StartedAt},
                    {noreply, State#st{watched = Rest, stats = record(RestaurantId, Entry, Now, Stats)}}
            end;
        error ->
            {noreply, State}
    end;
handle_info(_Other, State) ->
    {noreply, State}.

%% ---- internals ----

%% A normal stop or a supervisor shutdown is not a crash.
orderly(normal) -> true;
orderly(shutdown) -> true;
orderly({shutdown, _}) -> true;
orderly(_) -> false.

record(RestaurantId, Entry, Now, Stats) ->
    Old = maps:get(RestaurantId, Stats, #{restarts => 0, last_restart_at => undefined, history => []}),
    New = Old#{restarts := maps:get(restarts, Old) + 1,
               last_restart_at := Now,
               history := lists:sublist([Entry | maps:get(history, Old)], ?MAX_HISTORY)},
    maps:put(RestaurantId, New, Stats).

public(#{restarts := Restarts, last_restart_at := LastAt, history := History}) ->
    #{restarts => Restarts,
      last_restart_at => rfc3339(LastAt),
      crashed_pids => History}.

rfc3339(undefined) -> null;
rfc3339(Seconds) ->
    list_to_binary(calendar:system_time_to_rfc3339(Seconds, [{offset, "Z"}])).

describe(Reason) ->
    Text = lists:flatten(io_lib:format("~0p", [Reason])),
    list_to_binary(lists:sublist(Text, 200)).
