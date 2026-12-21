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
%%   Handlers      #{cancel := CancelFun, book := BookFun}, see gw_cancel:handle/2 and gw_booking:handle/2
-spec handle(binary(), integer(), map()) -> {reply, map()} | {retry, term()}.
handle(Body, RestaurantId, Handlers) ->
    Decoded = try json:decode(Body)
              catch _:_ -> malformed_json
              end,
    case Decoded of
        Command when is_map(Command) -> route(Command, RestaurantId, Handlers);
        malformed_json -> {reply, rejected(null, <<"Malformed JSON">>)};
        _ -> {reply, rejected(null, <<"Command must be a JSON object">>)}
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
                Operation when Operation =:= <<"group_create">>;
                               Operation =:= <<"group_respond">>;
                               Operation =:= <<"group_confirm">>;
                               Operation =:= <<"group_cancel">> ->
                    Group = maps:get(group, Handlers, fun gw_groups:handle/1),
                    Group(Command);
                Operation when Operation =:= <<"waitlist_join">>;
                               Operation =:= <<"waitlist_leave">>;
                               Operation =:= <<"waitlist_respond">> ->
                    Waitlist = maps:get(waitlist, Handlers, fun gw_waitlist:handle/1),
                    Waitlist(Command);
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
