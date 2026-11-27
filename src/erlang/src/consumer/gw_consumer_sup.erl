%% Supervises one consumer per restaurant id (GATHERSEAT_RESTAURANT_IDS).
%% A consumer that crashes is restarted on its own; the others keep running.
%% More than 10 restarts within 10 seconds make this supervisor give up and escalate to the main file.
-module(gw_consumer_sup).
-behaviour(supervisor).

-export([start_link/0, child_spec/0, init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

%% Child specification used by the main file (gatherseat_worker).
child_spec() ->
    #{id => ?MODULE,
      start => {?MODULE, start_link, []},
      restart => permanent,
      shutdown => infinity,
      type => supervisor}.

init([]) ->
    Consumers = [#{id => {consumer, RestaurantId},
                   start => {gw_consumer, start_link, [RestaurantId]},
                   restart => permanent,
                   shutdown => 5000,
                   type => worker}
                 || RestaurantId <- gw_config:restaurant_ids()],
    {ok, {#{strategy => one_for_one, intensity => 10, period => 10}, Consumers}}.
