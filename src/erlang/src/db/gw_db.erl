%% MySQL access. The worker never writes SQL of its own: it calls the stored procedures, which hold the
%% transaction and locking logic (db/booking_commands.sql).
-module(gw_db).

-export([connect/0, cancel_booking/3]).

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
