package it.unipi.dsmt.gatherseatweb.messaging;

import com.google.gson.JsonObject;
import com.google.gson.JsonParser;
import com.rabbitmq.client.AMQP;
import com.rabbitmq.client.Channel;
import com.rabbitmq.client.Connection;
import com.rabbitmq.client.ConnectionFactory;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;

/**
 * Sends JSON commands to the restaurant queues and waits for the reply (request/reply over RabbitMQ).
 *
 * Replies use RabbitMQ direct reply-to on a short-lived channel, so a reply can only reach the call that
 * sent the command, and it is also checked against the correlation id. Commands are published persistent
 * and mandatory: if no queue can receive one, the call fails fast as UNAVAILABLE.
 *
 * Configuration (environment): GATHERSEAT_AMQP_PASSWORD (required), GATHERSEAT_AMQP_HOST (127.0.0.1),
 * GATHERSEAT_AMQP_PORT (5672), GATHERSEAT_AMQP_USER (gatherseat).
 */
public final class CommandPublisher {

    public static final String COMMAND_EXCHANGE = "gatherseat.commands.v1";
    private static final String DIRECT_REPLY_TO = "amq.rabbitmq.reply-to";

    private static final CommandPublisher INSTANCE = new CommandPublisher();

    private volatile Connection connection;

    private CommandPublisher() {
    }

    public static CommandPublisher getInstance() {
        return INSTANCE;
    }

    /** Thrown inside the future when the broker returns an unroutable message. */
    private static final class NotDelivered extends Exception {
    }

    /** Thrown inside the future when the connection is lost after the command was published. */
    private static final class ConnectionLost extends Exception {
    }

    /**
     * Publishes {@code command} to routing key {@code restaurant.<restaurantId>} and waits up to
     * {@code timeoutMs} for the reply whose correlation id equals {@code requestId}.
     */
    public CommandResult call(long restaurantId, String requestId, JsonObject command, long timeoutMs) {
        Channel channel;
        try {
            channel = connection().createChannel();
        } catch (IOException | TimeoutException | IllegalStateException e) {
            System.out.println("[gatherseat.amqp]: broker unavailable: " + e.getMessage());
            return CommandResult.unavailable("The message broker is unavailable.");
        }

        try {
            CompletableFuture<String> reply = new CompletableFuture<>();
            channel.addReturnListener(returned -> reply.completeExceptionally(new NotDelivered()));
            channel.basicConsume(DIRECT_REPLY_TO, true,
                    (tag, delivery) -> {
                        if (requestId.equals(delivery.getProperties().getCorrelationId())) {
                            reply.complete(new String(delivery.getBody(), StandardCharsets.UTF_8));
                        }
                    },
                    tag -> { },
                    (tag, signal) -> reply.completeExceptionally(new ConnectionLost()));

            AMQP.BasicProperties props = new AMQP.BasicProperties.Builder()
                    .contentType("application/json")
                    .deliveryMode(2)
                    .correlationId(requestId)
                    .messageId(requestId)
                    .replyTo(DIRECT_REPLY_TO)
                    .build();
            channel.basicPublish(COMMAND_EXCHANGE, "restaurant." + restaurantId, true, props,
                    command.toString().getBytes(StandardCharsets.UTF_8));

            return parseReply(reply.get(timeoutMs, TimeUnit.MILLISECONDS));
        } catch (TimeoutException e) {
            return CommandResult.unknown("No reply from the reservation service in time.");
        } catch (ExecutionException e) {
            if (e.getCause() instanceof NotDelivered) {
                return CommandResult.unavailable("The reservation service is not receiving commands.");
            }
            return CommandResult.unknown("Connection to the broker was lost before a reply arrived.");
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            return CommandResult.unknown("Interrupted while waiting for a reply.");
        } catch (IOException e) {
            System.out.println("[gatherseat.amqp]: publish failed: " + e.getMessage());
            return CommandResult.unavailable("Could not send the command.");
        } finally {
            closeQuietly(channel);
        }
    }

    /**
     * How long to wait for a worker's reply before reporting an unknown outcome (milliseconds).
     * GATHERSEAT_COMMAND_TIMEOUT_MS, or the older GATHERSEAT_CANCEL_TIMEOUT_MS, or 5000.
     */
    public static long replyTimeoutMs() {
        for (String name : new String[]{"GATHERSEAT_COMMAND_TIMEOUT_MS", "GATHERSEAT_CANCEL_TIMEOUT_MS"}) {
            String v = System.getenv(name);
            if (v != null && !v.isEmpty()) {
                try {
                    return Long.parseLong(v);
                } catch (NumberFormatException ignored) {
                    // try the next name, then the default
                }
            }
        }
        return 5000;
    }

    public void close() {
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

    static CommandResult parseReply(String json) {
        try {
            JsonObject obj = JsonParser.parseString(json).getAsJsonObject();
            String code = obj.get("code").getAsString();
            String message = obj.has("message") && !obj.get("message").isJsonNull()
                    ? obj.get("message").getAsString() : null;
            Long reservationId = obj.has("reservation_id") && !obj.get("reservation_id").isJsonNull()
                    ? obj.get("reservation_id").getAsLong() : null;
            return switch (code) {
                case "CONFIRMED", "CANCELLED", "ALREADY_CANCELLED",
                     "GROUP_CREATED", "RESPONDED", "GROUP_CONFIRMED", "GROUP_CANCELLED" ->
                        CommandResult.success(code, reservationId, obj);
                default -> CommandResult.rejected(code, message);
            };
        } catch (RuntimeException e) {
            // A reply we cannot understand proves nothing about what happened.
            return CommandResult.unknown("Unreadable reply from the reservation service.");
        }
    }

    private Connection connection() throws IOException, TimeoutException {
        Connection c = connection;
        if (c == null || !c.isOpen()) {
            synchronized (this) {
                c = connection;
                if (c == null || !c.isOpen()) {
                    c = newConnection();
                    connection = c;
                }
            }
        }
        return c;
    }

    private Connection newConnection() throws IOException, TimeoutException {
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
        factory.setAutomaticRecoveryEnabled(true);
        return factory.newConnection("gatherseat-web");
    }

    private static void closeQuietly(Channel channel) {
        try {
            if (channel.isOpen()) {
                channel.close();
            }
        } catch (Exception ignored) {
            // channel already gone
        }
    }

    private static String env(String name, String fallback) {
        String v = System.getenv(name);
        return (v == null || v.isEmpty()) ? fallback : v;
    }
}
