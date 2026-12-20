package it.unipi.dsmt.gatherseatweb.websocket;

import com.google.gson.JsonObject;

import jakarta.servlet.http.HttpSession;
import jakarta.websocket.CloseReason;
import jakarta.websocket.EndpointConfig;
import jakarta.websocket.OnClose;
import jakarta.websocket.OnError;
import jakarta.websocket.OnOpen;
import jakarta.websocket.Session;
import jakarta.websocket.server.ServerEndpoint;

import java.io.IOException;
import java.util.Collection;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;

/**
 * Live events for the signed-in customer: /ws/events.
 *
 * Every connection belongs to the user of the HTTP session that opened it (see {@link HttpSessionConfigurator}).
 * Events are delivered with {@link #sendTo}, only to that user's connections. There is no broadcast: group events
 * are private. Browsers never send anything we act on, so incoming messages are ignored.
 */
@ServerEndpoint(value = "/ws/events", configurator = HttpSessionConfigurator.class)
public class EventEndpoint {

    private static final Map<Long, Set<Session>> BY_USER = new ConcurrentHashMap<>();

    @OnOpen
    public void onOpen(Session session, EndpointConfig config) {
        Object id = config.getUserProperties().get(HttpSessionConfigurator.USER_ID);
        if (!(id instanceof Long userId)) {
            close(session, CloseReason.CloseCodes.VIOLATED_POLICY, "Sign in first.");
            return;
        }
        session.getUserProperties().put(HttpSessionConfigurator.USER_ID, userId);
        session.getUserProperties().put(HttpSessionConfigurator.HTTP_SESSION,
                config.getUserProperties().get(HttpSessionConfigurator.HTTP_SESSION));
        BY_USER.computeIfAbsent(userId, k -> ConcurrentHashMap.newKeySet()).add(session);
        System.out.println("[gatherseat.websocket]: connected, user " + userId + ", session " + session.getId());
        send(session, hello());
    }

    @OnClose
    public void onClose(Session session) {
        remove(session);
    }

    @OnError
    public void onError(Session session, Throwable error) {
        System.out.println("[gatherseat.websocket]: error on session " + session.getId() + ": " + error.getMessage());
        remove(session);
    }

    /**
     * Sends {@code json} to every open connection of each listed user. A connection whose HTTP session has ended
     * (sign-out or timeout) is closed instead of receiving anything.
     */
    public static void sendTo(Collection<Long> userIds, String json) {
        for (Long userId : userIds) {
            Set<Session> sessions = BY_USER.get(userId);
            if (sessions == null) {
                continue;
            }
            for (Session session : sessions) {
                if (!session.isOpen() || !stillSignedIn(session)) {
                    close(session, CloseReason.CloseCodes.VIOLATED_POLICY, "Signed out.");
                    remove(session);
                    continue;
                }
                send(session, json);
            }
        }
    }

    public static int connectedClients() {
        return BY_USER.values().stream().mapToInt(Set::size).sum();
    }

    private static boolean stillSignedIn(Session session) {
        Object http = session.getUserProperties().get(HttpSessionConfigurator.HTTP_SESSION);
        if (!(http instanceof HttpSession httpSession)) {
            return false;
        }
        try {
            return httpSession.getAttribute("user") != null;
        } catch (IllegalStateException invalidated) {
            return false;
        }
    }

    private static void remove(Session session) {
        Object id = session.getUserProperties().get(HttpSessionConfigurator.USER_ID);
        if (id instanceof Long userId) {
            Set<Session> sessions = BY_USER.get(userId);
            if (sessions != null) {
                sessions.remove(session);
                if (sessions.isEmpty()) {
                    BY_USER.remove(userId, sessions);
                }
            }
        }
    }

    private static void send(Session session, String message) {
        if (session.isOpen()) {
            session.getAsyncRemote().sendText(message);
        }
    }

    private static void close(Session session, CloseReason.CloseCode code, String reason) {
        try {
            session.close(new CloseReason(code, reason));
        } catch (IOException | IllegalStateException ignored) {
            // already closing
        }
    }

    /** What the browser's events client expects: {"type": ..., "message": ...}. */
    private static String hello() {
        JsonObject object = new JsonObject();
        object.addProperty("type", "connected");
        object.addProperty("message", "Connected to GatherSeat events");
        return object.toString();
    }
}
