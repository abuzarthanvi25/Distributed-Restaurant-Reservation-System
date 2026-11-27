%% Pure handling of a command message (no RabbitMQ and no MySQL in here, so it is easy to unit test).
%% The database call is passed in as a function.
-module(gw_cancel).

-export([handle/2]).

%% handle(Body, CancelFun) -> {reply, ReplyMap} | {retry, Reason}
%%   Body       the raw JSON of the command
%%   CancelFun  fun(ReservationId, CustomerId) -> {ok, Code} | {rejected, Message} | {error, Reason}
%%   {reply, Map}   publish Map to the caller (if there is one), then acknowledge the message
%%   {retry, Why}   infrastructure trouble: send no reply and no ack, put the message back on the queue
-spec handle(binary(), fun((integer(), integer()) -> term())) -> {reply, map()} | {retry, term()}.
handle(Body, CancelFun) ->
    try json:decode(Body) of
        Command when is_map(Command) ->
            dispatch(Command, CancelFun);
        _ ->
            {reply, rejected(null, null, <<"Command must be a JSON object">>)}
    catch
        _:_ ->
            {reply, rejected(null, null, <<"Malformed JSON">>)}
    end.

dispatch(#{<<"operation">> := <<"cancel">>} = Command, CancelFun) ->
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
    end;
dispatch(Command, _CancelFun) ->
    Operation = maps:get(<<"operation">>, Command, null),
    Message = case Operation of
                  null -> <<"Missing operation">>;
                  _ when is_binary(Operation) -> <<"Unsupported operation: ", Operation/binary>>;
                  _ -> <<"Unsupported operation">>
              end,
    {reply, #{<<"request_id">> => maps:get(<<"request_id">>, Command, null),
              <<"code">> => <<"UNSUPPORTED">>, <<"message">> => Message}}.

rejected(RequestId, ReservationId, Message) ->
    #{<<"request_id">> => RequestId, <<"code">> => <<"REJECTED">>,
      <<"reservation_id">> => ReservationId, <<"message">> => Message}.
