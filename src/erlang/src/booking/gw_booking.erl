%% The `book` command: pure handling of one decoded command (no RabbitMQ and no MySQL in here, so it is easy
%% to unit test). The database call is passed in as a function. gw_dispatch decodes the message and calls this.
%%
%% The stored procedure book_table decides everything (smallest free table, one booking per member and slot,
%% slot must exist and be in the future) and is idempotent per request id. This module only checks the shape of
%% the command and turns the procedure's answer into the reply. Reply codes from the procedure:
%%   CONFIRMED (with reservation_id and table_id), NO_TABLE, MEMBER_SLOT_CONFLICT, SLOT_UNAVAILABLE
%% plus CONFLICT (a duplicate-key race that lost, see gw_db) and REJECTED (invalid command).
-module(gw_booking).

-export([handle/2]).

-define(MAX_REQUEST_ID_BYTES, 100).

%% handle(Command, BookFun) -> {reply, ReplyMap} | {retry, Reason}
%%   BookFun  fun(RequestId, CustomerId, RestaurantId, SlotId, Guests) ->
%%                {ok, ResultMap} | {rejected, Message} | {error, Reason}
%%   {reply, Map}   publish Map to the caller (if there is one), then acknowledge the message
%%   {retry, Why}   infrastructure trouble: send no reply and no ack, put the message back on the queue
%%                  (safe, because the procedure returns the stored result for a repeated request id)
-spec handle(map(), fun((binary(), integer(), integer(), integer(), integer()) -> term())) ->
          {reply, map()} | {retry, term()}.
handle(Command, BookFun) ->
    RequestId = maps:get(<<"request_id">>, Command, null),
    ActorId = maps:get(<<"actor_id">>, Command, null),
    RestaurantId = maps:get(<<"restaurant_id">>, Command, null),
    SlotId = maps:get(<<"slot_id">>, Command, null),
    Guests = maps:get(<<"guests">>, Command, null),
    case valid(RequestId, ActorId, RestaurantId, SlotId, Guests) of
        false ->
            {reply, rejected(RequestId, <<"Invalid or missing fields">>)};
        true ->
            case BookFun(RequestId, ActorId, RestaurantId, SlotId, Guests) of
                {ok, #{<<"code">> := _} = Result} ->
                    {reply, reply(RequestId, Result)};
                {ok, Other} ->
                    {retry, {unexpected_result, Other}};
                {rejected, Message} ->
                    {reply, rejected(RequestId, Message)};
                {error, Reason} ->
                    {retry, Reason}
            end
    end.

valid(RequestId, ActorId, RestaurantId, SlotId, Guests) ->
    is_binary(RequestId) andalso byte_size(RequestId) >= 1 andalso byte_size(RequestId) =< ?MAX_REQUEST_ID_BYTES
        andalso is_integer(ActorId) andalso ActorId > 0
        andalso is_integer(RestaurantId) andalso RestaurantId > 0
        andalso is_integer(SlotId) andalso SlotId > 0
        andalso is_integer(Guests) andalso Guests >= 1.

%% Only the fields of the contract are passed on.
reply(RequestId, Result) ->
    maps:merge(#{<<"request_id">> => RequestId},
               maps:with([<<"code">>, <<"reservation_id">>, <<"table_id">>], Result)).

rejected(RequestId, Message) ->
    #{<<"request_id">> => RequestId, <<"code">> => <<"REJECTED">>, <<"message">> => Message}.
