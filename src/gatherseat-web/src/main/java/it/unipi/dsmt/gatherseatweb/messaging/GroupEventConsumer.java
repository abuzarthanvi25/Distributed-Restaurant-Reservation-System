package it.unipi.dsmt.gatherseatweb.messaging;

import it.unipi.dsmt.gatherseatweb.websocket.EventEndpoint;

import com.rabbitmq.client.Channel;
import com.rabbitmq.client.Connection;
import com.rabbitmq.client.ConnectionFactory;
import com.rabbitmq.client.DeliverCallback;

import java.nio.charset.StandardCharsets;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.TimeUnit;

/**
 * Listens for group events on the broker and pushes them to the affected users' browsers.
 *
 * Each web server instance declares its own private queue, bound to "restaurant.*.group_changed" on the events
 * exchange. A queue shared between instances would hand an event to only one of them, and its users on the
 * other instances would hear nothing. The queue lives only as long as the connection (exclusive, auto-delete),
 * so a restarted instance starts clean and recovers anything it missed by polling.
 *
 * Messages are acknowledged after they were routed: routing only hands text to open sockets, and a lost push
 * is covered by polling in the pages.
 *
 * Configuration (environment): the same GATHERSEAT_AMQP_* variables as {@link CommandPublisher}.
 */
public final class GroupEventConsumer {

    public static final String EVENT_EXCHANGE = "gatherseat.events.v1";
    static final String BINDING_KEY = "restaurant.*.group_changed";
    private static final long RETRY_SECONDS = 5;

    private static final GroupEventConsumer INSTANCE = new GroupEventConsumer();

    private final GroupEventRouter router = new GroupEventRouter(2000);
    private final ScheduledExecutorService retry = Executors.newSingleThreadScheduledExecutor(r -> {
        Thread t = new Thread(r, "group-event-consumer");
        t.setDaemon(true);
        return t;
    });

    private volatile Connection connection;
    private volatile boolean running;

    private GroupEventConsumer() {
    }

    public static GroupEventConsumer getInstance() {
        return INSTANCE;
    }

    /** Starts listening. A broker that is down is retried in the background; it never blocks start-up. */
    public synchronized void start() {
        if (running) {
            return;
        }
        running = true;
        retry.execute(this::connect);
    }

    public synchronized void stop() {
        running = false;
        retry.shutdownNow();
        Connection c = connection;
        connection = null;
        if (c != null) {
            try {
                c.close(2000);
            } catch (Exception ignored) {
                // shutting down anyway
            }
        }
    }

    private void connect() {
        if (!running) {
            return;
        }
        try {
            Connection c = newConnection();
            c.addShutdownListener(cause -> {
                if (running && !cause.isInitiatedByApplication()) {
                    System.out.println("[gatherseat.events]: connection lost, reconnecting");
                    schedule();
                }
            });
            Channel channel = c.createChannel();
            channel.exchangeDeclare(EVENT_EXCHANGE, "topic", true);
            String queue = channel.queueDeclare("", false, true, true, null).getQueue();
            channel.queueBind(queue, EVENT_EXCHANGE, BINDING_KEY);
            channel.basicQos(50);

            DeliverCallback onMessage = (tag, delivery) -> {
                try {
                    router.route(delivery.getBody())
                            .ifPresent(r -> EventEndpoint.sendTo(r.userIds(), r.browserJson()));
                } catch (RuntimeException e) {
                    System.out.println("[gatherseat.events]: could not route an event: " + e.getMessage());
                } finally {
                    channel.basicAck(delivery.getEnvelope().getDeliveryTag(), false);
                }
            };
            channel.basicConsume(queue, false, onMessage, tag -> { });
            connection = c;
            System.out.println("[gatherseat.events]: listening for group events on " + queue);
        } catch (Exception e) {
            System.out.println("[gatherseat.events]: broker not reachable (" + e.getMessage() + "), retrying");
            schedule();
        }
    }

    private void schedule() {
        if (running) {
            try {
                retry.schedule(this::connect, RETRY_SECONDS, TimeUnit.SECONDS);
            } catch (RuntimeException ignored) {
                // executor already stopped
            }
        }
    }

    private static Connection newConnection() throws Exception {
        String password = System.getenv("GATHERSEAT_AMQP_PASSWORD");
        if (password == null || password.isEmpty()) {
            throw new IllegalStateException("GATHERSEAT_AMQP_PASSWORD is not set");
        }
        ConnectionFactory factory = new ConnectionFactory();
        factory.setHost(env("GATHERSEAT_AMQP_HOST", "127.0.0.1"));
        factory.setPort(Integer.parseInt(env("GATHERSEAT_AMQP_PORT", "5672")));
        factory.setUsername(env("GATHERSEAT_AMQP_USER", "gatherseat"));
        factory.setVirtualHost(env("GATHERSEAT_AMQP_VHOST", "/"));
        factory.setPassword(password);
        factory.setConnectionTimeout(3000);
        factory.setRequestedHeartbeat(30);
        // Reconnection is done here, not by the library: an exclusive queue dies with its connection, so a
        // recovered connection would have nothing bound. connect() declares everything again.
        factory.setAutomaticRecoveryEnabled(false);
        return factory.newConnection("gatherseat-web-events");
    }

    private static String env(String name, String fallback) {
        String v = System.getenv(name);
        return (v == null || v.isEmpty()) ? fallback : v;
    }
}
