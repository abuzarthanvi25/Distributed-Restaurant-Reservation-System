%% The `cancel` command: pure handling of one decoded command (no RabbitMQ and no MySQL in here, so it is easy
%% to unit test). The database call is passed in as a function. gw_dispatch decodes the message and calls this.
-module(gw_cancel).

-export([handle/2]).

%% handle(Command, CancelFun) -> {reply, ReplyMap} | {retry, Reason}
%%   Command    the decoded command (a map with binary keys)
%%   CancelFun  fun(ReservationId, CustomerId) -> {ok, Code} | {rejected, Message} | {error, Reason}
%%   {reply, Map}   publish Map to the caller (if there is one), then acknowledge the message
%%   {retry, Why}   infrastructure trouble: send no reply and no ack, put the message back on the queue
-spec handle(map(), fun((integer(), integer()) -> term())) -> {reply, map()} | {retry, term()}.
handle(Command, CancelFun) ->
    RequestId = maps:get(<<"request_id">>, Command, null),
    ReservationId = maps:get(<<"reservation_id">>, Command, null),
    ActorId = maps:get(<<"actor_id">>, Command, null),
    case is_integer(ReservationId) andalso is_integer(ActorId) andalso is_binary(RequestId) of
        false ->
            {reply, rejected(RequestId, ReservationId, <<"Invalid or missing fields">>)};
        true ->
            case CancelFun(ReservationId, ActorId) of
                {ok, Code} ->
                    {reply, #{<<"request_id">> => RequestId, <<"code">> => Code,
                              <<"reservation_id">> => ReservationId}};
                {rejected, Message} ->
                    {reply, rejected(RequestId, ReservationId, Message)};
                {error, Reason} ->
                    {retry, Reason}
            end
    end.

rejected(RequestId, ReservationId, Message) ->
    #{<<"request_id">> => RequestId, <<"code">> => <<"REJECTED">>,
      <<"reservation_id">> => ReservationId, <<"message">> => Message}.
