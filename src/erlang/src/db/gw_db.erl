%% MySQL access. The worker never writes SQL of its own: it calls the stored procedures, which hold the
%% transaction and locking logic (db/booking_commands.sql and db/group_commands.sql).
-module(gw_db).

-export([connect/0, cancel_booking/3, book_table/6]).
-export([create_group/6, respond_group/4, confirm_group/4, cancel_group/3, expire_group/2,
         expired_group_ids/1]).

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

%% CALL book_table(RequestId, CustomerId, RestaurantId, SlotId, Guests).
%% The procedure answers with one JSON document, for example
%%   {"code": "CONFIRMED", "reservation_id": 7, "table_id": 2}   or   {"code": "NO_TABLE"}
%% Returns {ok, ResultMap}        the decoded document (business refusals are results, not errors)
%%      or {rejected, Message}    invalid parameters or a reused request id (SQLSTATE 45000)
%%      or {error, Reason}        an infrastructure error; the caller should retry (safe: the procedure
%%                                returns the stored result for a repeated request id).
%% A duplicate-key error (1062) means two bookings raced for the same table or member and this one lost.
%% The procedure's locks make that very unlikely; it is reported as the explicit code CONFLICT.
book_table(Conn, RequestId, CustomerId, RestaurantId, SlotId, Guests) ->
    Args = [RequestId, CustomerId, RestaurantId, SlotId, Guests],
    try mysql:query(Conn, <<"CALL book_table(?, ?, ?, ?, ?)">>, Args) of
        {ok, _Columns, [[Json]]} -> decode_result(Json);
        {ok, [{_Columns, [[Json]]} | _]} -> decode_result(Json);
        {error, {1062, _SqlState, _Message}} -> {ok, #{<<"code">> => <<"CONFLICT">>}};
        {error, {_ErrNo, <<"45000">>, Message}} -> {rejected, Message};
        {error, Other} -> {error, Other};
        Other -> {error, {unexpected, Other}}
    catch
        exit:Reason -> {error, {exit, Reason}}
    end.

%% ---- group bookings (db/group_commands.sql) ----
%% Every procedure answers like book_table: {ok, ResultMap} | {rejected, Message} | {error, Reason}.
%% create_group and confirm_group are idempotent per request id; respond_group, cancel_group and expire_group
%% are idempotent by state, so all of them are safe to retry after an {error, _}.

%% CALL create_group(RequestId, OrganizerId, RestaurantId, SlotId, InviteeEmailsJson).
%% Emails is the list of invited emails; it is normalised (trimmed, lower-cased, sorted) here.
create_group(Conn, RequestId, OrganizerId, RestaurantId, SlotId, Emails) ->
    Json = iolist_to_binary(json:encode(gw_group:normalise_emails(Emails))),
    call_result(Conn, <<"CALL create_group(?, ?, ?, ?, ?)">>,
                [RequestId, OrganizerId, RestaurantId, SlotId, Json]).

%% CALL respond_group(GroupId, UserId, 'accept' | 'decline').
respond_group(Conn, GroupId, UserId, Response) ->
    call_result(Conn, <<"CALL respond_group(?, ?, ?)">>, [GroupId, UserId, Response]).

%% CALL confirm_group(RequestId, GroupId, OrganizerId).
confirm_group(Conn, RequestId, GroupId, OrganizerId) ->
    call_result(Conn, <<"CALL confirm_group(?, ?, ?)">>, [RequestId, GroupId, OrganizerId]).

%% CALL cancel_group(GroupId, OrganizerId).
cancel_group(Conn, GroupId, OrganizerId) ->
    call_result(Conn, <<"CALL cancel_group(?, ?)">>, [GroupId, OrganizerId]).

%% CALL expire_group(GroupId). Used by gw_expiry; a NOOP result means someone else decided first.
expire_group(Conn, GroupId) ->
    call_result(Conn, <<"CALL expire_group(?)">>, [GroupId]).

%% CALL list_expired_groups(): {ok, [GroupId]} (at most 100, oldest deadline first) | {error, Reason}.
expired_group_ids(Conn) ->
    try mysql:query(Conn, <<"CALL list_expired_groups()">>, []) of
        {ok, _Columns, Rows} -> {ok, [Id || [Id] <- Rows]};
        {ok, [{_Columns, Rows} | _]} -> {ok, [Id || [Id] <- Rows]};
        {error, Other} -> {error, Other};
        Other -> {error, {unexpected, Other}}
    catch
        exit:Reason -> {error, {exit, Reason}}
    end.

call_result(Conn, Sql, Args) ->
    try mysql:query(Conn, Sql, Args) of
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
