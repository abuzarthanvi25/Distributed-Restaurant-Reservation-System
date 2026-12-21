%% GatherSeat Erlang worker: MAIN FILE and single source of truth.
%%
%% This module is both the OTP application callback and the top supervisor. It is the only place
%% that decides which components run and in which order. Every component lives in its own folder
%% under src/ and only exposes a child_spec/0 (and its own API); none of them starts another one.
%%
%%   src/config/    gw_config            environment-based configuration
%%   src/restarts/  gw_restart_log       records crashes of the consumers (count and dead pids)
%%   src/consumer/  gw_consumer_sup      one supervised consumer per restaurant queue
%%                  gw_consumer          the consumer (RabbitMQ in, MySQL, reply out)
%%   src/dispatch/  gw_dispatch          decodes a message and routes it by `operation`
%%   src/cancel/    gw_cancel            pure handling of the `cancel` command
%%   src/booking/   gw_booking           pure handling of the `book` command
%%   src/outbox/    gw_outbox            confirmed transactional event publication
%%   src/group/     gw_groups, gw_group, gw_group_sup, gw_group_recovery
%%                  supervised group lifecycles and persisted deadline recovery
%%   src/db/        gw_db                MySQL access (stored procedures)
%%   src/health/    gw_health            status report (workers, nodes, connections, restarts)
%%                  gw_health_http       tiny HTTP server that serves the report on GET /health
%%
%% Supervision tree (rest_for_one: a child restarts everything started after it):
%%   gatherseat_worker
%%     |- gw_restart_log
%%     |- gw_consumer_sup (one_for_one) -> gw_consumer per restaurant id (permanent)
%%     |- gw_health_http
%% gw_restart_log comes first on purpose. It must outlive the consumers it watches. If it ever restarts,
%% the consumers are restarted too, so that they register with it again.
-module(gatherseat_worker).
-behaviour(application).
-behaviour(supervisor).

-export([start/2, stop/1]).
-export([start_link/0, init/1]).
-export([status/0]).

%% ---- application callbacks ----

start(_Type, _Args) -> start_link().

stop(_State) -> ok.

%% ---- top supervisor ----

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    Children = [
        gw_restart_log:child_spec(),
        gw_group_sup:child_spec(),
        gw_group_recovery:child_spec(),
        gw_consumer_sup:child_spec(),
        gw_health_http:child_spec(),
        gw_outbox:child_spec(),
        gw_waitlist_recovery:child_spec()
    ],
    {ok, {#{strategy => rest_for_one, intensity => 5, period => 10}, Children}}.

%% ---- public API ----

%% Current status of the whole worker (same data as GET /health).
status() -> gw_health:status().
