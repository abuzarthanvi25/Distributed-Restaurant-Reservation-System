%% At-least-once publisher. A transaction holds a SKIP LOCKED row until its
%% mandatory publish is routed and confirmed. Crash after publish causes replay
%% with the same event_id, so consumers must deduplicate/invalidate safely.
-module(gw_outbox).
-behaviour(gen_server).
-include_lib("amqp_client/include/amqp_client.hrl").
-export([child_spec/0, start_link/0, status/0, publish/3, event_type/2]).
-export([init/1, handle_info/2, handle_call/3, handle_cast/2, terminate/2]).
-record(st, {db, conn, chan, published = 0, last_error = undefined}).

child_spec() -> #{id => ?MODULE, start => {?MODULE, start_link, []}}.
start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).
status() ->
    try gen_server:call(?MODULE, status, 1000)
    catch exit:_ -> #{ready => false, last_error => <<"unavailable">>}
    end.

init([]) ->
    process_flag(trap_exit, true),
    self() ! poll,
    {ok, #st{}}.

handle_call(status, _From, #st{db = Db, chan = Chan, published = Count, last_error = Error} = S) ->
    {reply, #{ready => alive(Db) andalso alive(Chan), published => Count,
              last_error => describe(Error)}, S};
handle_call(_Request, _From, S) -> {reply, ignored, S}.
handle_cast(_Message, S) -> {noreply, S}.

handle_info(poll, S) ->
    try connected(S) of
        Ready ->
            case deliver_one(Ready) of
                empty -> schedule(500, Ready#st{last_error = undefined});
                published ->
                    self() ! poll,
                    {noreply, Ready#st{published = Ready#st.published + 1, last_error = undefined}};
                {error, Reason} -> failed(Reason, Ready)
            end
    catch Class:Reason -> failed({Class, Reason}, S)
    end;
handle_info({'EXIT', Pid, Reason}, #st{db = Db, conn = Conn, chan = Chan} = S)
  when Pid =:= Db; Pid =:= Conn; Pid =:= Chan ->
    %% An outstanding poll handles reconnect. No extra poll/timer is created.
    {noreply, (teardown(S))#st{last_error = {connection_closed, Reason}}};
handle_info(_Other, S) -> {noreply, S}.

terminate(_Reason, S) -> teardown(S), ok.

schedule(Ms, S) -> erlang:send_after(Ms, self(), poll), {noreply, S}.
failed(Reason, S) ->
    logger:warning("event outbox retry: ~p", [Reason]),
    schedule(1500, (teardown(S))#st{last_error = Reason}).

connected(#st{db = Db, conn = Conn, chan = Chan} = S)
  when is_pid(Db), is_pid(Conn), is_pid(Chan) -> S;
connected(S) ->
    %% Preserve each partial resource on failure so it can always be closed.
    {ok, Db} = gw_db:connect(),
    try amqp_connection:start(gw_config:amqp_params()) of
        {ok, Conn} ->
            link(Conn),
            try
                {ok, Chan} = amqp_connection:open_channel(Conn),
                link(Chan),
                #'exchange.declare_ok'{} = amqp_channel:call(Chan,
                    #'exchange.declare'{exchange = event_exchange(), type = <<"topic">>, durable = true}),
                #'confirm.select_ok'{} = amqp_channel:call(Chan, #'confirm.select'{}),
                amqp_channel:register_return_handler(Chan, self()),
                amqp_channel:register_confirm_handler(Chan, self()),
                S#st{db = Db, conn = Conn, chan = Chan}
            catch Class:Reason:Stack ->
                close(Conn, fun amqp_connection:close/1),
                erlang:raise(Class, Reason, Stack)
            end;
        Error -> error({amqp_connect, Error})
    catch Class0:Reason0:Stack0 ->
        close(Db, fun mysql:stop/1),
        erlang:raise(Class0, Reason0, Stack0)
    end.

event_exchange() -> list_to_binary(gw_config:env("GATHERSEAT_EVENT_EXCHANGE", "gatherseat.events.v1")).

deliver_one(#st{db = Db, chan = Chan}) ->
    try
        ok = gw_db:outbox_begin(Db),
        case gw_db:outbox_next(Db, gw_config:restaurant_ids()) of
            empty -> ok = gw_db:outbox_commit(Db), empty;
            {ok, #{id := Id} = Row} ->
                ok = publish(Chan, Row, 5000),
                after_confirm(Row),
                ok = gw_db:outbox_mark(Db, Id),
                ok = gw_db:outbox_commit(Db),
                published
        end
    catch Class:Reason ->
        catch gw_db:outbox_rollback(Db),
        {error, {Class, Reason}}
    end.

publish(Chan, #{event_id := EventId, routing_key := Key, payload := Payload}, Timeout) ->
    Seq = amqp_channel:next_publish_seqno(Chan),
    Props = #'P_basic'{content_type = <<"application/json">>, delivery_mode = 2,
                       message_id = EventId, type = event_type(Key, Payload)},
    ok = amqp_channel:call(Chan,
        #'basic.publish'{exchange = event_exchange(), routing_key = Key, mandatory = true},
        #amqp_msg{props = Props, payload = Payload}),
    await_confirm(Seq, erlang:monotonic_time(millisecond) + Timeout, false).

await_confirm(Seq, Deadline, Returned) ->
    Remaining = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {#'basic.return'{reply_code = Code}, #amqp_msg{}} ->
            await_confirm(Seq, Deadline, {unroutable, Code});
        #'basic.ack'{delivery_tag = Tag, multiple = Multiple}
          when Tag =:= Seq; Multiple andalso Tag >= Seq ->
            case Returned of false -> ok; Reason -> error(Reason) end;
        #'basic.nack'{} -> error(publish_nacked)
    after Remaining -> error(publish_confirm_timeout)
    end.

-ifdef(TEST).
after_confirm(Row) ->
    case application:get_env(gatherseat_worker, test_outbox_after_confirm) of
        {ok, Hook} -> Hook(Row);
        undefined -> ok
    end.
-else.
after_confirm(_Row) -> ok.
-endif.

teardown(#st{db = Db, conn = Conn, chan = Chan} = S) ->
    [catch unlink(P) || P <- [Db, Conn, Chan], is_pid(P)],
    close(Conn, fun amqp_connection:close/1),
    close(Db, fun mysql:stop/1),
    S#st{db = undefined, conn = undefined, chan = undefined}.
close(Pid, Fun) when is_pid(Pid) -> catch unlink(Pid), catch Fun(Pid), ok;
close(_Other, _Fun) -> ok.
alive(Pid) -> is_pid(Pid) andalso is_process_alive(Pid).
describe(undefined) -> null;
describe(Error) -> list_to_binary(lists:sublist(lists:flatten(io_lib:format("~0p", [Error])), 200)).

%% Keep the AMQP type consistent with the durable payload and topic routing key.
%% Do not originate waitlist events until the Java consumer binds their topic.
event_type(Key, Payload) ->
    #{<<"type">> := Type, <<"restaurant_id">> := Restaurant} = json:decode(Payload),
    true = is_binary(Type) andalso byte_size(Type) > 0 andalso byte_size(Type) =< 255,
    true = is_integer(Restaurant) andalso Restaurant > 0,
    Key = <<"restaurant.", (integer_to_binary(Restaurant))/binary, ".", Type/binary>>,
    Type.
