%% Turns one raw message into a reply: decodes the JSON once, checks that the command belongs to the queue it
%% arrived on, and hands it to the handler of its `operation`. No RabbitMQ and no MySQL in here: the database
%% calls are passed in, so this is unit tested without infrastructure.
%%
%% To add a command: write a handler module like gw_cancel or gw_booking, add its database function to gw_db,
%% add a clause to route/3 below, and pass the function in from gw_consumer.
-module(gw_dispatch).

-export([handle/3]).

%% handle(Body, RestaurantId, Handlers) -> {reply, ReplyMap} | {retry, Reason}
%%   Body          raw JSON of the message
%%   RestaurantId  the restaurant whose queue the message came from
%%   Handlers      #{cancel := CancelFun, book := BookFun, group_create := Fun, group_respond := Fun,
%%                   group_confirm := Fun, group_cancel := Fun}, see gw_cancel:handle/2, gw_booking:handle/2
%%                   and gw_group:handle/3. Only the handler of the routed operation has to be present.
-spec handle(binary(), integer(), map()) -> {reply, map()} | {retry, term()}.
handle(Body, RestaurantId, Handlers) ->
    try json:decode(Body) of
        Command when is_map(Command) ->
            route(Command, RestaurantId, Handlers);
        _ ->
            {reply, rejected(null, <<"Command must be a JSON object">>)}
    catch
        _:_ ->
            {reply, rejected(null, <<"Malformed JSON">>)}
    end.

route(Command, RestaurantId, Handlers) ->
    RequestId = maps:get(<<"request_id">>, Command, null),
    case maps:get(<<"restaurant_id">>, Command, null) of
        Other when is_integer(Other), Other =/= RestaurantId ->
            %% Each queue belongs to one restaurant; never act for another one.
            {reply, rejected(RequestId, <<"Command was sent to the wrong restaurant queue">>)};
        _ ->
            case maps:get(<<"operation">>, Command, null) of
                <<"cancel">> -> gw_cancel:handle(Command, maps:get(cancel, Handlers));
                <<"book">> -> gw_booking:handle(Command, maps:get(book, Handlers));
                <<"group_create">> -> gw_group:handle(create, Command, maps:get(group_create, Handlers));
                <<"group_respond">> -> gw_group:handle(respond, Command, maps:get(group_respond, Handlers));
                <<"group_confirm">> -> gw_group:handle(confirm, Command, maps:get(group_confirm, Handlers));
                <<"group_cancel">> -> gw_group:handle(cancel, Command, maps:get(group_cancel, Handlers));
                null -> {reply, unsupported(RequestId, <<"Missing operation">>)};
                Operation when is_binary(Operation) ->
                    {reply, unsupported(RequestId, <<"Unsupported operation: ", Operation/binary>>)};
                _ -> {reply, unsupported(RequestId, <<"Unsupported operation">>)}
            end
    end.

unsupported(RequestId, Message) ->
    #{<<"request_id">> => RequestId, <<"code">> => <<"UNSUPPORTED">>, <<"message">> => Message}.

rejected(RequestId, Message) ->
    #{<<"request_id">> => RequestId, <<"code">> => <<"REJECTED">>, <<"message">> => Message}.
