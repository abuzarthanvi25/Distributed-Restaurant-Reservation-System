%% One consumer per restaurant queue (a gen_server).
%%
%% It owns an AMQP connection and channel and a MySQL connection, and reconnects by itself (after
%% ?RECONNECT_MS) when any of them dies. If the consumer process itself crashes, gw_consumer_sup restarts it.
%%
%% Delivery rules (prefetch 1, manual ack):
%%   - the command is handled, then the reply is published, then the message is acknowledged;
%%   - on a database error nothing is replied or acknowledged, and the message is put back on the queue
%%     after ?RETRY_DELAY_MS, so the command is retried and the caller meanwhile sees an unknown outcome;
%%   - if this process dies after the database commit but before the ack, RabbitMQ redelivers the message
%%     and the stored procedure returns the existing booking or ALREADY_CANCELLED.
-module(gw_consumer).
-behaviour(gen_server).
-include_lib("amqp_client/include/amqp_client.hrl").

-export([start_link/1, status/1, name/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(RECONNECT_MS, 2000).
-define(RETRY_DELAY_MS, 1500).

-record(st, {id, conn, chan, db, ctag, processed = 0, started_at, last_error}).

%% ---- API ----

start_link(RestaurantId) ->
    gen_server:start_link({local, name(RestaurantId)}, ?MODULE, RestaurantId, []).

%% Registered name of the consumer for a restaurant.
name(RestaurantId) ->
    list_to_atom("gw_consumer_" ++ integer_to_list(RestaurantId)).

%% Status map of one consumer, or `unresponsive` if it is not running or does not answer in time.
status(RestaurantId) ->
    try gen_server:call(name(RestaurantId), status, 1000)
    catch exit:_ -> unresponsive
    end.

%% ---- gen_server ----

init(RestaurantId) ->
    process_flag(trap_exit, true),
    %% So that a crash of this process is recorded (it cannot record its own death).
    gw_restart_log:watch(RestaurantId, self()),
    self() ! connect,
    {ok, #st{id = RestaurantId, started_at = erlang:system_time(second)}}.

handle_call(status, _From, State) ->
    {reply, status_map(State), State};
handle_call(_Request, _From, State) ->
    {reply, ignored, State}.

handle_cast(_Message, State) ->
    {noreply, State}.

handle_info(connect, State) ->
    case connect(State) of
        {ok, Connected} ->
            {noreply, Connected#st{last_error = undefined}};
        {error, Reason, Partial} ->
            logger:warning("restaurant ~p: connect failed: ~p; retrying in ~p ms",
                           [State#st.id, Reason, ?RECONNECT_MS]),
            erlang:send_after(?RECONNECT_MS, self(), connect),
            {noreply, (teardown(Partial))#st{last_error = Reason}}
    end;

handle_info(#'basic.consume_ok'{}, State) ->
    {noreply, State};

handle_info({#'basic.deliver'{delivery_tag = Tag, redelivered = Redelivered},
             #amqp_msg{props = Props, payload = Body}},
            #st{id = Id, chan = Chan, db = Db} = State) ->
    Handlers = #{
        cancel => fun(ReservationId, CustomerId) ->
                      gw_db:cancel_booking(Db, ReservationId, CustomerId)
                  end,
        book => fun(RequestId, CustomerId, RestaurantId, SlotId, Guests) ->
                    gw_db:book_table(Db, RequestId, CustomerId, RestaurantId, SlotId, Guests)
                end,
        group_create => fun(RequestId, OrganizerId, RestaurantId, SlotId, Emails) ->
                            gw_db:create_group(Db, RequestId, OrganizerId, RestaurantId, SlotId, Emails)
                        end,
        group_respond => fun(GroupId, UserId, Response) ->
                             gw_db:respond_group(Db, GroupId, UserId, Response)
                         end,
        group_confirm => fun(RequestId, GroupId, OrganizerId) ->
                             gw_db:confirm_group(Db, RequestId, GroupId, OrganizerId)
                         end,
        group_cancel => fun(GroupId, OrganizerId) ->
                            gw_db:cancel_group(Db, GroupId, OrganizerId)
                        end
    },
    case gw_dispatch:handle(Body, Id, Handlers) of
        {reply, Reply} ->
            before_reply(Reply, Redelivered),
            maybe_reply(Chan, Props, Reply),
            amqp_channel:cast(Chan, #'basic.ack'{delivery_tag = Tag}),
            {noreply, State#st{processed = State#st.processed + 1}};
        {retry, Reason} ->
            logger:error("restaurant ~p: database error ~p; requeueing in ~p ms",
                         [Id, Reason, ?RETRY_DELAY_MS]),
            %% Not sleeping here: the process must stay responsive for health checks.
            erlang:send_after(?RETRY_DELAY_MS, self(), {requeue, Chan, Tag}),
            {noreply, State#st{last_error = Reason}}
    end;

%% Put a message back, but only on the channel it was delivered on (a delivery tag is meaningless on a
%% new channel, and the old channel's unacked messages are already requeued by RabbitMQ).
handle_info({requeue, Chan, Tag}, #st{chan = Chan} = State) when is_pid(Chan) ->
    case is_process_alive(Chan) of
        true -> amqp_channel:cast(Chan, #'basic.nack'{delivery_tag = Tag, requeue = true});
        false -> ok
    end,
    {noreply, State};
handle_info({requeue, _OldChan, _Tag}, State) ->
    {noreply, State};

handle_info(#'basic.cancel'{}, State) ->
    {stop, consumer_cancelled, State};

handle_info({'EXIT', Pid, Reason}, #st{conn = Conn, chan = Chan, db = Db} = State) ->
    case lists:member(Pid, [Conn, Chan, Db]) of
        true ->
            logger:warning("restaurant ~p: ~p exited (~p); reconnecting", [State#st.id, Pid, Reason]),
            erlang:send_after(?RECONNECT_MS, self(), connect),
            {noreply, (teardown(State))#st{last_error = {exited, Reason}}};
        false ->
            {noreply, State}
    end;

handle_info(_Other, State) ->
    {noreply, State}.

terminate(_Reason, State) ->
    teardown(State),
    ok.

%% ---- connecting ----

%% Opens the resources one after the other. On failure the state still holds everything opened so far,
%% so the caller can close it again.
connect(State) ->
    Steps = [fun open_db/1, fun open_amqp/1, fun open_channel/1, fun declare_queue/1, fun subscribe/1],
    connect(State, Steps).

connect(State, []) ->
    logger:info("restaurant ~p: consuming ~s", [State#st.id, gw_config:queue(State#st.id)]),
    {ok, State};
connect(State, [Step | Rest]) ->
    try Step(State) of
        Next -> connect(Next, Rest)
    catch
        Class:Reason -> {error, {Class, Reason}, State}
    end.

open_db(State) ->
    {ok, Db} = gw_db:connect(),
    State#st{db = Db}.

open_amqp(State) ->
    {ok, Conn} = amqp_connection:start(gw_config:amqp_params()),
    link(Conn),
    State#st{conn = Conn}.

open_channel(#st{conn = Conn} = State) ->
    {ok, Chan} = amqp_connection:open_channel(Conn),
    link(Chan),
    State#st{chan = Chan}.

declare_queue(#st{id = Id, chan = Chan} = State) ->
    Exchange = gw_config:exchange(),
    Queue = gw_config:queue(Id),
    #'exchange.declare_ok'{} = amqp_channel:call(Chan,
        #'exchange.declare'{exchange = Exchange, type = <<"topic">>, durable = true}),
    #'queue.declare_ok'{} = amqp_channel:call(Chan, #'queue.declare'{queue = Queue, durable = true}),
    #'queue.bind_ok'{} = amqp_channel:call(Chan,
        #'queue.bind'{queue = Queue, exchange = Exchange, routing_key = gw_config:routing_key(Id)}),
    #'basic.qos_ok'{} = amqp_channel:call(Chan, #'basic.qos'{prefetch_count = 1}),
    State.

subscribe(#st{id = Id, chan = Chan} = State) ->
    #'basic.consume_ok'{consumer_tag = Tag} = amqp_channel:subscribe(Chan,
        #'basic.consume'{queue = gw_config:queue(Id), no_ack = false}, self()),
    State#st{ctag = Tag}.

teardown(#st{conn = Conn, chan = Chan, db = Db} = State) ->
    [quietly(fun() -> unlink(Pid) end) || Pid <- [Conn, Chan, Db], is_pid(Pid)],
    [quietly(fun() -> amqp_connection:close(Conn) end) || is_pid(Conn)],
    [quietly(fun() -> mysql:stop(Db) end) || is_pid(Db)],
    State#st{conn = undefined, chan = undefined, db = undefined, ctag = undefined}.

%% Closing something that is already gone must not crash the consumer.
quietly(Fun) ->
    try Fun() catch _:_ -> ok end.

%% ---- replying ----

%% EUnit can pause a delivery after its database result, before publish and ack.
-ifdef(TEST).
before_reply(Reply, Redelivered) ->
    case application:get_env(gatherseat_worker, test_before_reply) of
        {ok, Hook} -> Hook(Reply, Redelivered);
        undefined -> ok
    end.
-else.
before_reply(_Reply, _Redelivered) -> ok.
-endif.

maybe_reply(Chan, #'P_basic'{reply_to = ReplyTo, correlation_id = CorrelationId}, Reply)
  when is_binary(ReplyTo), ReplyTo =/= <<>> ->
    Correlation = case CorrelationId of
                      undefined -> case maps:get(<<"request_id">>, Reply, null) of
                                       Id when is_binary(Id) -> Id;
                                       _ -> undefined
                                   end;
                      Given -> Given
                  end,
    Payload = iolist_to_binary(json:encode(Reply)),
    Props = #'P_basic'{content_type = <<"application/json">>, delivery_mode = 2,
                       correlation_id = Correlation},
    amqp_channel:call(Chan, #'basic.publish'{exchange = <<>>, routing_key = ReplyTo},
                      #amqp_msg{props = Props, payload = Payload});
maybe_reply(_Chan, _Props, _Reply) ->
    ok.

%% ---- status ----

status_map(#st{id = Id, conn = Conn, chan = Chan, db = Db, ctag = Tag, processed = Processed,
               started_at = StartedAt, last_error = LastError}) ->
    #{restaurant_id => Id,
      queue => gw_config:queue(Id),
      pid => list_to_binary(pid_to_list(self())),
      amqp_connected => alive(Conn) andalso alive(Chan),
      db_connected => alive(Db),
      consuming => Tag =/= undefined,
      processed => Processed,
      started_at => list_to_binary(calendar:system_time_to_rfc3339(StartedAt, [{offset, "Z"}])),
      last_error => describe(LastError)}.

alive(Pid) -> is_pid(Pid) andalso is_process_alive(Pid).

describe(undefined) -> null;
describe(Reason) ->
    Text = lists:flatten(io_lib:format("~0p", [Reason])),
    list_to_binary(lists:sublist(Text, 200)).
