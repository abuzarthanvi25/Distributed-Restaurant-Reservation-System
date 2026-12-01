%% The group commands: STUB.
%%
%% gw_dispatch routes group_create, group_respond, group_confirm and group_cancel here. Until group bookings are
%% implemented every one of them is answered with REJECTED ("Group bookings are not implemented"), without
%% calling the database function, so the web app shows its normal "could not be completed" message.
%%
%% To implement: validate the decoded command (request_id of 1 to 100 bytes, positive integer actor_id and
%% restaurant_id, plus slot_id and 1 to 49 invitee emails for create, group_id for the others, and "accept" or
%% "decline" for respond), call Fun with the arguments below, and turn its answer into the reply like gw_booking:
%%   {ok, #{<<"code">> := _} = Result} -> {reply, reply(RequestId, Result)}   (copy only the contract's fields)
%%   {rejected, Message}               -> {reply, rejected(RequestId, Message)}
%%   {error, Reason}                   -> {retry, Reason}                     (infrastructure: requeue)
%% The previous implementation, with its unit tests, is in git history:
%%   git show cdbf7b3:src/erlang/src/group/gw_group.erl
%%   git show cdbf7b3:src/erlang/test/gw_group_tests.erl
%% Reply fields and codes: messaging/contract.json (group_create, group_respond, group_confirm, group_cancel).
-module(gw_group).

-export([handle/3, normalise_emails/1]).

%% handle(Operation, Command, Fun) -> {reply, ReplyMap}
%%   Operation  create | respond | confirm | cancel
%%   Fun        the database function of that operation (see gw_db); the stub never calls it
%%              create   fun(RequestId, ActorId, RestaurantId, SlotId, Emails)
%%              respond  fun(GroupId, ActorId, Response)
%%              confirm  fun(RequestId, GroupId, ActorId)
%%              cancel   fun(GroupId, ActorId)
-spec handle(create | respond | confirm | cancel, map(), fun()) -> {reply, map()}.
handle(_Operation, Command, _Fun) ->
    {reply, #{<<"request_id">> => maps:get(<<"request_id">>, Command, null),
              <<"code">> => <<"REJECTED">>,
              <<"message">> => <<"Group bookings are not implemented">>}}.

%% Trim, lower-case and sort the invited emails, so that the same invitation always has the same fingerprint.
%% (Kept: the database wrapper for create_group is meant to use it.)
-spec normalise_emails([binary()]) -> [binary()].
normalise_emails(Emails) ->
    lists:usort([string:lowercase(string:trim(Email)) || Email <- Emails]).
