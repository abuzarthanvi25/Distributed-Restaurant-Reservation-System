package it.unipi.dsmt.gatherseatweb.servlet;

import com.google.gson.Gson;
import com.google.gson.JsonElement;
import com.google.gson.JsonObject;
import com.google.gson.JsonParseException;
import com.google.gson.JsonParser;
import it.unipi.dsmt.gatherseatweb.db.NotificationDao;
import it.unipi.dsmt.gatherseatweb.dto.ApiResponse;
import it.unipi.dsmt.gatherseatweb.model.Notification;
import it.unipi.dsmt.gatherseatweb.model.User;

import jakarta.servlet.annotation.WebServlet;
import jakarta.servlet.http.HttpServlet;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;

import java.io.IOException;
import java.sql.SQLException;
import java.util.List;
import java.util.UUID;
import java.util.stream.Collectors;

/**
 * The signed-in user's notifications.
 *
 *   GET  /api/notifications   {unread, items}: the 20 newest, newest first, and how many are unread in total
 *   POST /api/notifications   body {upTo: id}: marks everything up to that id as read, answers {unread}
 *
 * The user id always comes from the session. The page polls GET; the bell shows "unread".
 */
@WebServlet("/api/notifications")
public class NotificationServlet extends HttpServlet {

    private static final int LIMIT = 20;

    /** Body of the "data" field. */
    static final class Feed {
        final int unread;
        final List<Notification> items;

        Feed(int unread, List<Notification> items) {
            this.unread = unread;
            this.items = items;
        }
    }

    private final Gson gson = new Gson();
    private final NotificationDao notifications = new NotificationDao();

    @Override
    protected void doGet(HttpServletRequest req, HttpServletResponse resp) throws IOException {
        String requestId = UUID.randomUUID().toString();
        prepare(resp);
        User user = (User) req.getSession().getAttribute("user");
        try {
            Feed feed = new Feed(notifications.unreadCount(user.getId()), notifications.latest(user.getId(), LIMIT));
            write(resp, HttpServletResponse.SC_OK, ApiResponse.success("OK", requestId, feed));
        } catch (SQLException | IllegalStateException e) {
            fail(resp, requestId, e);
        }
    }

    @Override
    protected void doPost(HttpServletRequest req, HttpServletResponse resp) throws IOException {
        String requestId = UUID.randomUUID().toString();
        prepare(resp);
        User user = (User) req.getSession().getAttribute("user");

        Long upTo = parseUpTo(req.getReader().lines().collect(Collectors.joining("\n")));
        if (upTo == null) {
            write(resp, HttpServletResponse.SC_BAD_REQUEST, ApiResponse.error("Send {\"upTo\": id}.", requestId));
            return;
        }
        try {
            notifications.markRead(user.getId(), upTo);
            Feed feed = new Feed(notifications.unreadCount(user.getId()), List.of());
            write(resp, HttpServletResponse.SC_OK, ApiResponse.success("OK", requestId, feed));
        } catch (SQLException | IllegalStateException e) {
            fail(resp, requestId, e);
        }
    }

    /** The "upTo" id of a body, or null when it is missing or not a positive whole number. */
    static Long parseUpTo(String body) {
        try {
            JsonElement parsed = JsonParser.parseString(body == null ? "" : body);
            if (!parsed.isJsonObject()) {
                return null;
            }
            JsonObject json = parsed.getAsJsonObject();
            JsonElement upTo = json.get("upTo");
            if (upTo == null || !upTo.isJsonPrimitive() || !upTo.getAsJsonPrimitive().isNumber()) {
                return null;
            }
            long value = upTo.getAsBigDecimal().longValueExact();
            return value >= 1 ? value : null;
        } catch (JsonParseException | ArithmeticException | NumberFormatException e) {
            return null;
        }
    }

    private void fail(HttpServletResponse resp, String requestId, Exception e) throws IOException {
        System.out.println("[gatherseat.notifications]: failed: " + e.getMessage());
        write(resp, HttpServletResponse.SC_SERVICE_UNAVAILABLE,
                ApiResponse.error("Notifications are temporarily unavailable.", requestId));
    }

    private static void prepare(HttpServletResponse resp) {
        resp.setContentType("application/json");
        resp.setCharacterEncoding("UTF-8");
        resp.setHeader("Cache-Control", "no-store");
    }

    private void write(HttpServletResponse resp, int status, ApiResponse<?> body) throws IOException {
        resp.setStatus(status);
        resp.getWriter().write(gson.toJson(body));
    }
}
