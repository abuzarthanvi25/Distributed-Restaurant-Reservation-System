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

%% ---- group bookings: STUBS ----
%% The real wrappers called db/group_commands.sql and decoded its JSON answer like book_table does. Until group
%% bookings are implemented, none of them touches the database: the commands are refused (the caller turns
%% {rejected, _} into a REJECTED reply) and the sweeper has nothing to do. The previous implementation is in
%% git history: git show cdbf7b3:src/erlang/src/db/gw_db.erl
%%
%% To implement, each one returns {ok, ResultMap} | {rejected, Message} | {error, Reason} (see book_table):
%%   create_group(Conn, RequestId, OrganizerId, RestaurantId, SlotId, Emails)  CALL create_group(?, ?, ?, ?, ?)
%%                                           with the emails normalised by gw_group:normalise_emails/1, as JSON
%%   respond_group(Conn, GroupId, UserId, <<"accept">> | <<"decline">>)         CALL respond_group(?, ?, ?)
%%   confirm_group(Conn, RequestId, GroupId, OrganizerId)                       CALL confirm_group(?, ?, ?)
%%   cancel_group(Conn, GroupId, OrganizerId)                                   CALL cancel_group(?, ?)
%%   expire_group(Conn, GroupId)                                                CALL expire_group(?)
%%   expired_group_ids(Conn)  {ok, [GroupId]} | {error, Reason}                 CALL list_expired_groups()

-define(NOT_IMPLEMENTED, {rejected, <<"Group bookings are not implemented">>}).

create_group(_Conn, _RequestId, _OrganizerId, _RestaurantId, _SlotId, _Emails) -> ?NOT_IMPLEMENTED.

respond_group(_Conn, _GroupId, _UserId, _Response) -> ?NOT_IMPLEMENTED.

confirm_group(_Conn, _RequestId, _GroupId, _OrganizerId) -> ?NOT_IMPLEMENTED.

cancel_group(_Conn, _GroupId, _OrganizerId) -> ?NOT_IMPLEMENTED.

expire_group(_Conn, _GroupId) -> {ok, #{<<"code">> => <<"NOOP">>, <<"status">> => <<"NOT_IMPLEMENTED">>}}.

expired_group_ids(_Conn) -> {ok, []}.

decode_result(Json) when is_binary(Json) ->
    try json:decode(Json) of
        #{<<"code">> := _} = Result -> {ok, Result};
        Other -> {error, {unexpected_result, Other}}
    catch
        _:_ -> {error, {unreadable_result, Json}}
    end;
decode_result(Other) ->
    {error, {unexpected_result, Other}}.
