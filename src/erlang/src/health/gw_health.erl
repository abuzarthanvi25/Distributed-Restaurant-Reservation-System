%% Builds the status report served on GET /health (and returned by gatherseat_worker:status/0).
%%
%% Per restaurant consumer: is the process alive and answering, is it connected to RabbitMQ and MySQL,
%% is it consuming, how many commands it handled, how often it crashed and was restarted, and which
%% processes died (see gw_restart_log). Overall status:
%%   UP        every expected consumer is ready (connected and consuming)
%%   DEGRADED  some are ready
%%   DOWN      none is ready
-module(gw_health).

-export([status/0, json/1]).

status() ->
    Ids = gw_config:restaurant_ids(),
    Crashes = gw_restart_log:snapshot(),
    Details = [consumer_info(Id, Crashes) || Id <- Ids],
    Alive = length([D || D <- Details, maps:get(alive, D)]),
    Ready = length([D || D <- Details, maps:get(ready, D)]),
    Restarts = lists:sum([maps:get(restarts, D) || D <- Details]),
    Expected = length(Ids),
    #{status => overall(Expected, Ready),
      node => node(),
      nodes => [node() | nodes()],
      otp_release => list_to_binary(erlang:system_info(otp_release)),
      uptime_seconds => element(1, erlang:statistics(wall_clock)) div 1000,
      outbox => gw_outbox:status(),
      workers => #{expected => Expected, alive => Alive, ready => Ready,
                   restarts_total => Restarts, details => Details}}.

%% The report as a JSON binary.
json(Status) ->
    iolist_to_binary(json:encode(Status)).

overall(Expected, Ready) when Expected > 0, Ready =:= Expected -> <<"UP">>;
overall(_Expected, 0) -> <<"DOWN">>;
overall(_Expected, _Ready) -> <<"DEGRADED">>.

consumer_info(RestaurantId, Crashes) ->
    Restarts = maps:get(RestaurantId, Crashes,
                        #{restarts => 0, last_restart_at => null, crashed_pids => []}),
    Base = case gw_consumer:status(RestaurantId) of
               #{amqp_connected := Amqp, db_connected := Db, consuming := Consuming} = Info ->
                   Info#{alive => true, ready => Amqp andalso Db andalso Consuming, node => node()};
               unresponsive ->
                   #{restaurant_id => RestaurantId, queue => gw_config:queue(RestaurantId),
                     alive => false, ready => false, node => node()}
           end,
    maps:merge(Base, Restarts).
