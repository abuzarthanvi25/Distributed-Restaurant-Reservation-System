%% The group commands: pure handling of one decoded command (no RabbitMQ and no MySQL in here, so it is easy
%% to unit test). The database call is passed in as a function. gw_dispatch decodes the message and calls this.
%%
%% Four operations, each backed by a stored procedure (db/group_commands.sql) that decides everything:
%%   group_create   an organizer holds a table and invites registered customers by email
%%   group_respond  an invited member accepts or declines
%%   group_confirm  the organizer turns the hold into one reservation
%%   group_cancel   the organizer releases a pending hold
%% Reply codes: GROUP_CREATED, RESPONDED, GROUP_CONFIRMED, GROUP_CANCELLED, GROUP_EXPIRED, GROUP_CLOSED,
%% NOT_ORGANIZER, NOT_INVITED, UNKNOWN_INVITEE, NO_TABLE, MEMBER_SLOT_CONFLICT, SLOT_UNAVAILABLE,
%% plus CONFLICT (a duplicate-key race that lost, see gw_db) and REJECTED (invalid command).
%% Expiry has no command: gw_expiry calls the database directly when a deadline passes.
-module(gw_group).

-export([handle/3, normalise_emails/1]).

-define(MAX_REQUEST_ID_BYTES, 100).
-define(MAX_INVITEES, 49).

%% handle(Operation, Command, Fun) -> {reply, ReplyMap} | {retry, Reason}
%%   Operation  create | respond | confirm | cancel
%%   Fun        the database function of that operation (see gw_db), returning
%%              {ok, ResultMap} | {rejected, Message} | {error, Reason}
%%                create   fun(RequestId, ActorId, RestaurantId, SlotId, Emails)
%%                respond  fun(GroupId, ActorId, Response)   Response is <<"accept">> or <<"decline">>
%%                confirm  fun(RequestId, GroupId, ActorId)
%%                cancel   fun(GroupId, ActorId)
%%   {reply, Map}   publish Map to the caller (if there is one), then acknowledge the message
%%   {retry, Why}   infrastructure trouble: send no reply and no ack, put the message back on the queue
%%                  (safe: create and confirm are idempotent per request id, respond and cancel by state)
-spec handle(create | respond | confirm | cancel, map(), fun()) -> {reply, map()} | {retry, term()}.
handle(Operation, Command, Fun) ->
    RequestId = maps:get(<<"request_id">>, Command, null),
    case args(Operation, Command) of
        invalid ->
            {reply, rejected(RequestId, <<"Invalid or missing fields">>)};
        Args ->
            case erlang:apply(Fun, Args) of
                {ok, #{<<"code">> := _} = Result} -> {reply, reply(RequestId, Result)};
                {ok, Other} -> {retry, {unexpected_result, Other}};
                {rejected, Message} -> {reply, rejected(RequestId, Message)};
                {error, Reason} -> {retry, Reason}
            end
    end.

%% Trim, lower-case and sort the invited emails, so that the same invitation always has the same fingerprint
%% (what the database compares to detect a request id reused with different parameters).
-spec normalise_emails([binary()]) -> [binary()].
normalise_emails(Emails) ->
    lists:usort([string:lowercase(string:trim(Email)) || Email <- Emails]).

%% The arguments of the database function, or `invalid`.
args(create, Command) ->
    RequestId = maps:get(<<"request_id">>, Command, null),
    ActorId = maps:get(<<"actor_id">>, Command, null),
    RestaurantId = maps:get(<<"restaurant_id">>, Command, null),
    SlotId = maps:get(<<"slot_id">>, Command, null),
    Invitees = maps:get(<<"invitees">>, Command, null),
    case valid_request_id(RequestId) andalso pos_int(ActorId) andalso pos_int(RestaurantId)
         andalso pos_int(SlotId) andalso valid_invitees(Invitees) of
        true -> [RequestId, ActorId, RestaurantId, SlotId, Invitees];
        false -> invalid
    end;
args(respond, Command) ->
    RequestId = maps:get(<<"request_id">>, Command, null),
    ActorId = maps:get(<<"actor_id">>, Command, null),
    GroupId = maps:get(<<"group_id">>, Command, null),
    Response = maps:get(<<"response">>, Command, null),
    case valid_request_id(RequestId) andalso pos_int(ActorId) andalso pos_int(GroupId)
         andalso (Response =:= <<"accept">> orelse Response =:= <<"decline">>) of
        true -> [GroupId, ActorId, Response];
        false -> invalid
    end;
args(confirm, Command) ->
    RequestId = maps:get(<<"request_id">>, Command, null),
    ActorId = maps:get(<<"actor_id">>, Command, null),
    GroupId = maps:get(<<"group_id">>, Command, null),
    case valid_request_id(RequestId) andalso pos_int(ActorId) andalso pos_int(GroupId) of
        true -> [RequestId, GroupId, ActorId];
        false -> invalid
    end;
args(cancel, Command) ->
    RequestId = maps:get(<<"request_id">>, Command, null),
    ActorId = maps:get(<<"actor_id">>, Command, null),
    GroupId = maps:get(<<"group_id">>, Command, null),
    case valid_request_id(RequestId) andalso pos_int(ActorId) andalso pos_int(GroupId) of
        true -> [GroupId, ActorId];
        false -> invalid
    end.

valid_request_id(RequestId) ->
    is_binary(RequestId) andalso byte_size(RequestId) >= 1 andalso byte_size(RequestId) =< ?MAX_REQUEST_ID_BYTES.

pos_int(Value) -> is_integer(Value) andalso Value > 0.

valid_invitees(Invitees) when is_list(Invitees) ->
    Length = length(Invitees),
    Length >= 1 andalso Length =< ?MAX_INVITEES
        andalso lists:all(fun(Email) -> is_binary(Email) andalso byte_size(Email) >= 3
                                        andalso byte_size(Email) =< 255 end, Invitees);
valid_invitees(_) ->
    false.

%% Only the fields of the contract are passed on.
reply(RequestId, Result) ->
    maps:merge(#{<<"request_id">> => RequestId},
               maps:with([<<"code">>, <<"group_id">>, <<"table_id">>, <<"deadline_at">>,
                          <<"reservation_id">>, <<"guests">>, <<"response">>], Result)).

rejected(RequestId, Message) ->
    #{<<"request_id">> => RequestId, <<"code">> => <<"REJECTED">>, <<"message">> => Message}.
