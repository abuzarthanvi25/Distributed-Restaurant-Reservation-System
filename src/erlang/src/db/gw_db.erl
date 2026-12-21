%% MySQL access. The worker never writes SQL of its own: it calls the stored procedures, which hold the
%% transaction and locking logic (db/booking_commands.sql).
-module(gw_db).

-export([connect/0, cancel_booking/3, book_table/7]).
-export([execute/1, load/2, pending/1, expire/2]).
-export([waitlist_execute/1, waitlist_due/1, waitlist_expire/2]).
-export([outbox_begin/1, outbox_next/2, outbox_mark/2, outbox_commit/1, outbox_rollback/1]).

%% Opens a MySQL connection linked to the calling process.
connect() ->
    mysql:start_link(gw_config:mysql_opts()).

%% CALL cancel_booking(ReservationId, CustomerId).
%% Returns {ok, <<"CANCELLED">> | <<"ALREADY_CANCELLED">>}
%%      or {rejected, Message}   a business error (SQLSTATE 45000, e.g. not found or not yours)
%%      or {error, Reason}       an infrastructure error; the caller should retry later.
cancel_booking(Conn, ReservationId, CustomerId) ->
    try mysql:query(Conn, <<"CALL cancel_booking(?, ?)">>, [ReservationId, CustomerId]) of
        {ok, _Columns, [[Code]]} when is_binary(Code) -> {ok, Code};
        {ok, [{_Columns, [[Code]]} | _]} when is_binary(Code) -> {ok, Code};
        {error, {_ErrNo, <<"45000">>, Message}} -> {rejected, Message};
        {error, Other} -> {error, Other};
        Other -> {error, {unexpected, Other}}
    catch
        exit:Reason -> {error, {exit, Reason}}
    end.

%% CALL book_table_at(RequestId, CustomerId, RestaurantId, SlotId, Guests, TableId).
%% TableId is the table the customer chose, or null for "the smallest free table that fits" (migration 008).
%% The procedure answers with one JSON document, for example
%%   {"code": "CONFIRMED", "reservation_id": 7, "table_id": 2}   or   {"code": "NO_TABLE"}   or
%%   {"code": "TABLE_TAKEN"} / {"code": "TABLE_UNSUITABLE"} when the chosen table cannot be used
%% Returns {ok, ResultMap}        the decoded document (business refusals are results, not errors)
%%      or {rejected, Message}    invalid parameters or a reused request id (SQLSTATE 45000)
%%      or {error, Reason}        an infrastructure error; the caller should retry (safe: the procedure
%%                                returns the stored result for a repeated request id).
%% A duplicate-key error (1062) means two bookings raced for the same table or member and this one lost.
%% The procedure's locks make that very unlikely; it is reported as the explicit code CONFLICT.
book_table(Conn, RequestId, CustomerId, RestaurantId, SlotId, Guests, TableId) ->
    Args = [RequestId, CustomerId, RestaurantId, SlotId, Guests, TableId],
    try mysql:query(Conn, <<"CALL book_table_at(?, ?, ?, ?, ?, ?)">>, Args) of
        {ok, _Columns, [[Json]]} -> decode_result(Json);
        {ok, [{_Columns, [[Json]]} | _]} -> decode_result(Json);
        {error, {1062, _SqlState, _Message}} -> {ok, #{<<"code">> => <<"CONFLICT">>}};
        {error, {_ErrNo, <<"45000">>, Message}} -> {rejected, Message};
        {error, Other} -> {error, Other};
        Other -> {error, {unexpected, Other}}
    catch
        exit:Reason -> {error, {exit, Reason}}
    end.

decode_result(Json) when is_binary(Json) ->
    try json:decode(Json) of
        #{<<"code">> := _} = Result -> {ok, Result};
        Other -> {error, {unexpected_result, Other}}
    catch
        _:_ -> {error, {unreadable_result, Json}}
    end;
decode_result(Other) ->
    {error, {unexpected_result, Other}}.


%% Group adapter contract is documented in GROUP_INTEGRATION.md. The procedure
%% must commit changes, request result and outbox records in one transaction.
execute(#{<<"operation">> := <<"group_create">>} = C) ->
    Invites = iolist_to_binary(json:encode(maps:get(<<"invitees">>, C))),
    %% table_id is optional: null means "the smallest free table that fits" (migration 008).
    group_call(<<"CALL group_create_at(?, ?, ?, ?, ?, ?)">>,
               [maps:get(<<"request_id">>, C), maps:get(<<"actor_id">>, C),
                maps:get(<<"restaurant_id">>, C), maps:get(<<"slot_id">>, C), Invites,
                maps:get(<<"table_id">>, C, null)]);
execute(#{<<"operation">> := <<"group_respond">>} = C) ->
    group_call(<<"CALL group_respond(?, ?, ?, ?, ?)">>,
               [maps:get(<<"request_id">>, C), maps:get(<<"actor_id">>, C),
                maps:get(<<"restaurant_id">>, C), maps:get(<<"group_id">>, C),
                maps:get(<<"response">>, C)]);
execute(#{<<"operation">> := Operation} = C) ->
    Query = case Operation of
        <<"group_confirm">> -> <<"CALL group_confirm(?, ?, ?, ?)">>;
        <<"group_cancel">> -> <<"CALL group_cancel(?, ?, ?, ?)">>
    end,
    group_call(Query, [maps:get(<<"request_id">>, C), maps:get(<<"actor_id">>, C),
                      maps:get(<<"restaurant_id">>, C), maps:get(<<"group_id">>, C)]).

expire(Id, Restaurant) ->
    group_call(<<"CALL group_expire(?, ?)">>, [Id, Restaurant]).

load(Id, Restaurant) ->
    with_group_db(fun(Conn) ->
        Query = <<"SELECT status, GREATEST(0, TIMESTAMPDIFF(MICROSECOND, "
                  "NOW(6), deadline_at) DIV 1000) FROM group_booking "
                  "WHERE id = ? AND restaurant_id = ?">>,
        case mysql:query(Conn, Query, [Id, Restaurant]) of
            {ok, _, [[Status, Remaining]]} ->
                {ok, #{status => Status, remaining_ms => Remaining}};
            {ok, _, []} -> {error, not_found};
            Other -> {error, {group_load, Other}}
        end
    end).

pending(Restaurant) ->
    with_group_db(fun(Conn) ->
        case mysql:query(Conn, <<"SELECT id FROM group_booking "
                                "WHERE restaurant_id = ? AND status = 'PENDING'">>, [Restaurant]) of
            {ok, _, Rows} -> {ok, [Id || [Id] <- Rows]};
            Other -> {error, {pending_groups, Other}}
        end
    end).

group_call(Query, Args) ->
    with_group_db(fun(Conn) ->
        case mysql:query(Conn, Query, Args) of
            {ok, _Columns, [[Json]]} -> decode_result(Json);
            {ok, [{_Columns, [[Json]]} | _]} -> decode_result(Json);
            {error, {_ErrNo, <<"45000">>, Message}} -> {rejected, Message};
            Other -> {error, {group_procedure, Other}}
        end
    end).

with_group_db(Fun) ->
    try connect() of
        {ok, Conn} ->
            try Fun(Conn) after mysql:stop(Conn) end;
        Error -> {error, {group_connect, Error}}
    catch
        Class:Reason -> {error, {Class, Reason}}
    end.


%% Keep the claim locked until broker routing and publisher confirmation succeed.
%% A second publisher skips this row. SQL rollback or a lost connection releases it.
outbox_begin(Conn) ->
    ok = mysql:query(Conn, <<"SET TRANSACTION ISOLATION LEVEL READ COMMITTED">>),
    mysql:query(Conn, <<"START TRANSACTION">>).

outbox_next(_Conn, []) -> empty;
outbox_next(Conn, Restaurants) ->
    Placeholders = lists:join(",", lists:duplicate(length(Restaurants), "?")),
    Query = iolist_to_binary(["SELECT id, event_id, routing_key, payload FROM event_outbox ",
        "WHERE published_at IS NULL AND restaurant_id IN (", Placeholders,
        ") ORDER BY id LIMIT 1 FOR UPDATE SKIP LOCKED"]),
    case mysql:query(Conn, Query, Restaurants) of
        {ok, _, []} -> empty;
        {ok, _, [[Id, EventId, Key, Payload]]} ->
            {ok, #{id => Id, event_id => EventId, routing_key => Key, payload => Payload}};
        Error -> error({outbox_claim, Error})
    end.

outbox_mark(Conn, Id) ->
    ok = mysql:query(Conn, <<"UPDATE event_outbox SET published_at = CURRENT_TIMESTAMP(6) "
                            "WHERE id = ? AND published_at IS NULL">>, [Id]),
    case mysql:affected_rows(Conn) of
        1 -> ok;
        Other -> error({outbox_mark_count, Other})
    end.
outbox_commit(Conn) -> mysql:query(Conn, <<"COMMIT">>).
outbox_rollback(Conn) -> mysql:query(Conn, <<"ROLLBACK">>).

%% Migration 006 owns FIFO promotion, transaction locking and request replay.
waitlist_execute(#{<<"operation">> := Operation} = C) ->
    Common = [maps:get(<<"request_id">>, C), maps:get(<<"actor_id">>, C),
              maps:get(<<"restaurant_id">>, C)],
    {Query, Args} = case Operation of
        <<"waitlist_join">> -> {<<"CALL waitlist_join(?, ?, ?, ?, ?)">>,
            Common ++ [maps:get(<<"slot_id">>, C), maps:get(<<"guests">>, C)]};
        <<"waitlist_leave">> -> {<<"CALL waitlist_leave(?, ?, ?, ?)">>,
            Common ++ [maps:get(<<"entry_id">>, C)]};
        <<"waitlist_respond">> -> {<<"CALL waitlist_respond(?, ?, ?, ?, ?)">>,
            Common ++ [maps:get(<<"offer_id">>, C), maps:get(<<"response">>, C)]}
    end,
    group_call(Query, Args).

%% MySQL clock is authoritative. Bounded scans avoid an unbounded mailbox backlog.
waitlist_due(Restaurant) ->
    with_group_db(fun(Conn) ->
        case mysql:query(Conn, <<"SELECT id FROM waitlist_offer WHERE restaurant_id = ? "
                                "AND status = 'OFFERED' AND deadline_at <= NOW(6) "
                                "ORDER BY deadline_at, id LIMIT 100">>, [Restaurant]) of
            {ok, _, Rows} -> {ok, [Id || [Id] <- Rows]};
            Other -> {error, {waitlist_due, Other}}
        end
    end).

waitlist_expire(Offer, Restaurant) ->
    group_call(<<"CALL waitlist_expire(?, ?)">>, [Offer, Restaurant]).
