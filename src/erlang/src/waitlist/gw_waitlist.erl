%% Waiting-list AMQP adapter. MySQL owns allocation, deadlines and idempotency.
-module(gw_waitlist).
-export([handle/1, handle/2]).

handle(Command) -> handle(Command, fun gw_db:waitlist_execute/1).

handle(Command, Execute) ->
    case valid(Command) of
        false -> reply(Command, #{<<"code">> => <<"REJECTED">>,
                                   <<"message">> => <<"Invalid waiting-list command">>});
        true ->
            case Execute(Command) of
                {ok, #{<<"code">> := Code} = Result} when is_binary(Code) -> reply(Command, Result);
                {rejected, Message} -> reply(Command, #{<<"code">> => <<"REJECTED">>,
                                                        <<"message">> => Message});
                {error, Reason} -> {retry, Reason};
                Other -> {retry, {unexpected_waitlist_result, Other}}
            end
    end.

valid(Command) ->
    Id = maps:get(<<"request_id">>, Command, null),
    is_binary(Id) andalso byte_size(Id) > 0 andalso byte_size(Id) =< 100
        andalso positive(maps:get(<<"actor_id">>, Command, null))
        andalso positive(maps:get(<<"restaurant_id">>, Command, null))
        andalso valid_operation(Command).

valid_operation(#{<<"operation">> := <<"waitlist_join">>, <<"slot_id">> := Slot,
                  <<"guests">> := Guests}) -> positive(Slot) andalso positive(Guests) andalso Guests =< 20;
valid_operation(#{<<"operation">> := <<"waitlist_leave">>, <<"entry_id">> := Entry}) -> positive(Entry);
valid_operation(#{<<"operation">> := <<"waitlist_respond">>, <<"offer_id">> := Offer,
                  <<"response">> := Response}) -> positive(Offer) andalso
    lists:member(Response, [<<"accept">>, <<"decline">>]);
valid_operation(_) -> false.

positive(N) -> is_integer(N) andalso N > 0.

reply(Command, Result) ->
    {reply, Result#{<<"request_id">> => maps:get(<<"request_id">>, Command, null)}}.
