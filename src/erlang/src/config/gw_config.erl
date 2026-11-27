%% Configuration. Everything comes from environment variables, so the same build runs on a developer
%% machine and in Docker. Defaults match the local docker compose setup.
-module(gw_config).
-include_lib("amqp_client/include/amqp_client.hrl").

-export([env/2, restaurant_ids/0, exchange/0, queue/1, routing_key/1,
         amqp_params/0, mysql_opts/0, health_port/0]).

%% Returns the value of an environment variable, or Default when it is unset or empty.
env(Name, Default) ->
    case os:getenv(Name) of
        false -> Default;
        "" -> Default;
        Value -> Value
    end.

%% Restaurant ids this worker serves, e.g. GATHERSEAT_RESTAURANT_IDS=1,2
restaurant_ids() ->
    [list_to_integer(string:trim(Part))
     || Part <- string:tokens(env("GATHERSEAT_RESTAURANT_IDS", "1,2"), ","),
        string:trim(Part) =/= ""].

exchange() ->
    list_to_binary(env("GATHERSEAT_EXCHANGE", "gatherseat.commands.v1")).

queue(RestaurantId) ->
    list_to_binary(env("GATHERSEAT_QUEUE_PREFIX", "gatherseat.restaurant.")
                   ++ integer_to_list(RestaurantId)).

routing_key(RestaurantId) ->
    list_to_binary("restaurant." ++ integer_to_list(RestaurantId)).

amqp_params() ->
    #amqp_params_network{
       username = list_to_binary(env("GATHERSEAT_AMQP_USER", "gatherseat")),
       password = list_to_binary(env("GATHERSEAT_AMQP_PASSWORD", "")),
       virtual_host = list_to_binary(env("GATHERSEAT_AMQP_VHOST", "/")),
       host = env("GATHERSEAT_AMQP_HOST", "127.0.0.1"),
       port = list_to_integer(env("GATHERSEAT_AMQP_PORT", "5672")),
       heartbeat = 30,
       connection_timeout = 5000}.

mysql_opts() ->
    [{host, env("GATHERSEAT_DB_HOST", "127.0.0.1")},
     {port, list_to_integer(env("GATHERSEAT_DB_PORT", "3307"))},
     {user, env("GATHERSEAT_DB_USER", "gatherseat")},
     {password, env("GATHERSEAT_DB_PASSWORD", "")},
     {database, env("GATHERSEAT_DB_NAME", "gatherseat")},
     {connect_timeout, 5000},
     {query_timeout, 10000},
     {keep_alive, true}].

%% Port of the health HTTP server (0 picks a free port, used by tests).
health_port() ->
    list_to_integer(env("GATHERSEAT_HEALTH_PORT", "8090")).
