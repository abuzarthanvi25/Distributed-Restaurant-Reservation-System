-module(gw_group_sup).
-behaviour(supervisor).
-export([child_spec/0, start_link/0, init/1, ensure/3]).

child_spec() ->
    #{id => ?MODULE, start => {?MODULE, start_link, []}, type => supervisor}.
start_link() -> supervisor:start_link({local, ?MODULE}, ?MODULE, []).
init([]) -> {ok, {#{strategy => one_for_one, intensity => 10, period => 10}, []}}.

ensure(Id, Restaurant, Store) ->
    Spec = #{id => {group, Restaurant, Id}, start => {gw_group, start_link, [Id, Restaurant, Store]},
             restart => transient, shutdown => 5000, type => worker},
    case supervisor:start_child(?MODULE, Spec) of
        {ok, Pid} -> {ok, Pid};
        {error, {already_started, Pid}} -> {ok, Pid};
        {error, already_present} ->
            %% A normally retired transient child leaves an inactive specification.
            case supervisor:restart_child(?MODULE, {group, Restaurant, Id}) of
                {error, running} -> ensure(Id, Restaurant, Store);
                Result -> Result
            end;
        Error -> Error
    end.
