package it.unipi.dsmt.gatherseatweb.servlet;

import com.google.gson.Gson;
import com.google.gson.JsonElement;
import com.google.gson.JsonObject;
import com.google.gson.JsonParser;
import it.unipi.dsmt.gatherseatweb.db.BookingDao;
import it.unipi.dsmt.gatherseatweb.dto.ApiResponse;
import it.unipi.dsmt.gatherseatweb.messaging.CommandPublisher;
import it.unipi.dsmt.gatherseatweb.messaging.CommandResult;
import it.unipi.dsmt.gatherseatweb.model.Booking;
import it.unipi.dsmt.gatherseatweb.model.User;

import jakarta.servlet.annotation.WebServlet;
import jakarta.servlet.http.HttpServlet;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;

import java.io.IOException;
import java.sql.SQLException;
import java.util.Optional;
import java.util.UUID;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * POST /api/bookings/{id}/cancel: a customer cancels one of their own bookings.
 *
 * The servlet never changes the database itself. It checks ownership (read-only), then sends a
 * "cancel" command through RabbitMQ and reports what the worker answered:
 *   200 outcome CANCELLED          the worker confirmed the cancellation
 *   200 outcome ALREADY_CANCELLED  nothing to do (also what a retry after an unknown outcome sees)
 *   202 outcome UNKNOWN            no reply in time; the booking may or may not be cancelled
 *   404                            not your booking, or it does not exist (same answer on purpose)
 *   409                            the worker rejected the command
 *   503                            the command could not be delivered
 *
 * The customer id always comes from the session. The client may send {"requestId": "..."} so that
 * retrying after an UNKNOWN outcome reuses the same request.
 */
@WebServlet("/api/bookings/*")
public class CancelBookingServlet extends HttpServlet {

    private static final Pattern CANCEL_PATH = Pattern.compile("^/(\\d{1,18})/cancel$");
    private static final Pattern CLIENT_TOKEN = Pattern.compile("^[A-Za-z0-9-]{8,64}$");

    /** Body of the "data" field in the response. */
    static final class CancelData {
        final String outcome;
        final String requestId;
        final long reservationId;

        CancelData(String outcome, String requestId, long reservationId) {
            this.outcome = outcome;
            this.requestId = requestId;
            this.reservationId = reservationId;
        }
    }

    @FunctionalInterface
    interface CommandInvoker {
        CommandResult call(long restaurantId, String requestId, JsonObject command, long timeoutMs);
    }

    private final Gson gson = new Gson();
    private final BookingDao bookings;
    private final CommandInvoker invoker;

    public CancelBookingServlet() {
        this(new BookingDao(), (restaurantId, requestId, command, timeoutMs) ->
                CommandPublisher.getInstance().call(restaurantId, requestId, command, timeoutMs));
    }

    CancelBookingServlet(BookingDao bookings, CommandInvoker invoker) {
        this.bookings = bookings;
        this.invoker = invoker;
    }

    @Override
    protected void doPost(HttpServletRequest req, HttpServletResponse resp) throws IOException {
        resp.setContentType("application/json");
        resp.setCharacterEncoding("UTF-8");
        resp.setHeader("Cache-Control", "no-store");

        String requestId = UUID.randomUUID().toString();
        Matcher m = CANCEL_PATH.matcher(req.getPathInfo() == null ? "" : req.getPathInfo());
        if (!m.matches()) {
            write(resp, HttpServletResponse.SC_NOT_FOUND, ApiResponse.error("Not found.", requestId));
            return;
        }
        long reservationId = Long.parseLong(m.group(1));
        User user = (User) req.getSession().getAttribute("user");

        try {
            // 1. Ownership check. Nothing is published for somebody else's or a missing booking.
            Optional<Booking> owned = bookings.findOwned(user.getId(), reservationId);
            if (owned.isEmpty()) {
                write(resp, HttpServletResponse.SC_NOT_FOUND, ApiResponse.error("Booking not found.", requestId));
                return;
            }
            Booking booking = owned.get();
            if (Booking.STATUS_CANCELLED.equals(booking.getStatus())) {
                write(resp, HttpServletResponse.SC_OK, ApiResponse.success("This booking is already cancelled.",
                        requestId, new CancelData("ALREADY_CANCELLED", requestId, reservationId)));
                return;
            }

            // 2. Send the command. The same client token on a retry gives the same request id.
            String commandId = "cancel-" + reservationId + "-" + clientToken(req, requestId);
            JsonObject command = new JsonObject();
            command.addProperty("request_id", commandId);
            command.addProperty("operation", "cancel");
            command.addProperty("actor_id", user.getId());
            command.addProperty("restaurant_id", booking.getRestaurantId());
            command.addProperty("slot_id", booking.getSlotId());
            command.addProperty("reservation_id", reservationId);

            CommandResult result = invoker
                    .call(booking.getRestaurantId(), commandId, command, CommandPublisher.replyTimeoutMs());
            respond(resp, result, commandId, reservationId);
        } catch (SQLException | IllegalStateException e) {
            System.out.println("[gatherseat.bookings]: cancel failed: " + e.getMessage());
            write(resp, HttpServletResponse.SC_SERVICE_UNAVAILABLE,
                    ApiResponse.error("The service is temporarily unavailable. Please try again.", requestId));
        }
    }

    private void respond(HttpServletResponse resp, CommandResult result, String commandId, long reservationId)
            throws IOException {
        switch (result.kind()) {
            case SUCCESS -> write(resp, HttpServletResponse.SC_OK, ApiResponse.success(
                    "Booking cancelled.", commandId, new CancelData(result.code(), commandId, reservationId)));
            case UNKNOWN -> write(resp, HttpServletResponse.SC_ACCEPTED, ApiResponse.success(
                    "We could not confirm the cancellation yet. Please check again in a moment.",
                    commandId, new CancelData("UNKNOWN", commandId, reservationId)));
            case REJECTED -> {
                System.out.println("[gatherseat.bookings]: cancel rejected: " + result.code()
                        + " " + result.message());
                write(resp, HttpServletResponse.SC_CONFLICT,
                        ApiResponse.error("This booking could not be cancelled.", commandId));
            }
            case UNAVAILABLE -> write(resp, HttpServletResponse.SC_SERVICE_UNAVAILABLE,
                    ApiResponse.error("Cancellation is temporarily unavailable. Please try again.", commandId));
        }
    }

    /** Client-supplied retry token if it looks sane, otherwise a fresh random one. */
    private String clientToken(HttpServletRequest req, String fallback) {
        try {
            JsonElement body = JsonParser.parseReader(req.getReader());
            if (body != null && body.isJsonObject() && body.getAsJsonObject().has("requestId")) {
                String token = body.getAsJsonObject().get("requestId").getAsString();
                if (CLIENT_TOKEN.matcher(token).matches()) {
                    return token;
                }
            }
        } catch (RuntimeException | IOException ignored) {
            // empty or malformed body: use a fresh token
        }
        return fallback;
    }

    private void write(HttpServletResponse resp, int status, ApiResponse<?> body) throws IOException {
        resp.setStatus(status);
        resp.getWriter().write(gson.toJson(body));
    }
}
