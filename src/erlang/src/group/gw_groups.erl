%% Consumer entry point. Uses Java's existing group_* command names.
-module(gw_groups).
-export([handle/1, handle/2]).

handle(Command) -> handle(Command, gw_db).

handle(Command, Store) ->
    case valid(Command) of
        false ->
            {reply, #{<<"request_id">> => maps:get(<<"request_id">>, Command, null),
                      <<"code">> => <<"REJECTED">>, <<"message">> => <<"Invalid group command">>}};
        true -> dispatch(Command, Store)
    end.

dispatch(#{<<"operation">> := <<"group_create">>} = Command, Store) ->
    case Store:execute(Command) of
        {ok, #{<<"group_id">> := Id} = Reply} ->
            case gw_group_sup:ensure(Id, maps:get(<<"restaurant_id">>, Command), Store) of
                {ok, _Pid} -> {reply, with_request(Command, Reply)};
                Error -> {retry, Error}
            end;
        {ok, Reply} -> {reply, with_request(Command, Reply)};
        {rejected, Message} -> rejected(Command, Message);
        {error, Reason} -> {retry, Reason}
    end;
dispatch(#{<<"group_id">> := Id, <<"restaurant_id">> := Restaurant} = Command, Store) ->
    case gw_group_sup:ensure(Id, Restaurant, Store) of
        {ok, Pid} ->
            try gw_group:command(Pid, Command)
            catch exit:Reason -> {retry, {group_unavailable, Reason}}
            end;
        Error -> {retry, Error}
    end.

rejected(Command, Message) ->
    {reply, #{<<"request_id">> => maps:get(<<"request_id">>, Command),
              <<"code">> => <<"REJECTED">>, <<"message">> => Message}}.

valid(Command) ->
    Id = maps:get(<<"request_id">>, Command, null),
    is_binary(Id) andalso byte_size(Id) > 0 andalso byte_size(Id) =< 100
        andalso positive(maps:get(<<"actor_id">>, Command, null))
        andalso positive(maps:get(<<"restaurant_id">>, Command, null))
        andalso valid_operation(Command).

valid_operation(#{<<"operation">> := <<"group_create">>, <<"slot_id">> := Slot,
                  <<"invitees">> := Emails} = Command) when is_list(Emails) ->
    positive(Slot) andalso optional_table(Command) andalso length(Emails) >= 1 andalso length(Emails) =< 19
        andalso lists:all(fun(E) -> is_binary(E) andalso byte_size(E) > 0
                                      andalso byte_size(E) =< 254 end, Emails)
        andalso length(Emails) =:= length(lists:usort(Emails));
valid_operation(#{<<"operation">> := <<"group_respond">>, <<"group_id">> := Id,
                  <<"response">> := Response}) ->
    positive(Id) andalso lists:member(Response, [<<"accept">>, <<"decline">>]);
valid_operation(#{<<"operation">> := Operation, <<"group_id">> := Id})
  when Operation =:= <<"group_confirm">>; Operation =:= <<"group_cancel">> -> positive(Id);
valid_operation(_) -> false.

positive(N) -> is_integer(N) andalso N > 0.

%% The organizer may name a table (migration 008); absent or null means any table that fits.
optional_table(Command) ->
    case maps:get(<<"table_id">>, Command, null) of
        null -> true;
        TableId -> positive(TableId)
    end.

with_request(Command, Reply) ->
    Reply#{<<"request_id">> => maps:get(<<"request_id">>, Command)}.
