package it.unipi.dsmt.gatherseatweb.servlet;

import com.google.gson.Gson;
import com.google.gson.JsonObject;
import it.unipi.dsmt.gatherseatweb.db.RestaurantDao;
import it.unipi.dsmt.gatherseatweb.dto.ApiResponse;
import it.unipi.dsmt.gatherseatweb.messaging.CommandPublisher;
import it.unipi.dsmt.gatherseatweb.messaging.CommandResult;
import it.unipi.dsmt.gatherseatweb.model.User;
import it.unipi.dsmt.gatherseatweb.service.AvailabilityRequest;
import it.unipi.dsmt.gatherseatweb.service.BookingRequest;

import jakarta.servlet.annotation.WebServlet;
import jakarta.servlet.http.HttpServlet;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;

import java.io.IOException;
import java.sql.SQLException;
import java.util.UUID;
import java.util.stream.Collectors;

/**
 * POST /api/bookings: a customer books a table. Body {restaurantId, slotId, guests, tableId?, requestId?}.
 * tableId is the table picked on the floor plan; without it the worker picks the smallest free table that fits.
 *
 * The servlet never changes the database itself. It validates the request, checks that the restaurant offers a
 * future slot with that id (so a command is never sent to a queue that does not exist), then sends a "book"
 * command through RabbitMQ and reports what the worker answered:
 *   201 outcome CONFIRMED             booked (a repeated request returns the same reservation)
 *   202 outcome UNKNOWN               no reply in time; the booking may or may not exist. Send the same
 *                                     requestId again to find out: the answer is the stored result
 *   400                               invalid request
 *   409 outcome NO_TABLE              no free table fits at this time
 *       outcome MEMBER_SLOT_CONFLICT  the customer already has a booking in that slot
 *       outcome SLOT_UNAVAILABLE      the restaurant does not offer the slot, or it already started
 *       outcome TABLE_TAKEN           the chosen table is already booked at that time
 *       outcome TABLE_UNSUITABLE      the chosen table is not this restaurant's, or seats too few
 *       outcome CONFLICT              lost a race for the table; try again
 *       outcome REJECTED              anything else the worker refused
 *   503                               the command could not be delivered
 *
 * The customer id always comes from the session. Customers only (AccessPolicy). Booking is idempotent per
 * (customer, requestId): the request id sent to the worker is "book-<customer id>-<requestId>".
 */
@WebServlet("/api/bookings")
public class CreateBookingServlet extends HttpServlet {

    /** Body of the "data" field in the response. */
    static final class BookingData {
        final String outcome;
        final String requestId;
        final Long reservationId;
        /** The table the booking got (CONFIRMED only). */
        final Long tableId;

        BookingData(String outcome, String requestId, Long reservationId) {
            this(outcome, requestId, reservationId, null);
        }

        BookingData(String outcome, String requestId, Long reservationId, Long tableId) {
            this.outcome = outcome;
            this.requestId = requestId;
            this.reservationId = reservationId;
            this.tableId = tableId;
        }
    }

    private final Gson gson = new Gson();
    private final RestaurantDao restaurants = new RestaurantDao();

    @Override
    protected void doPost(HttpServletRequest req, HttpServletResponse resp) throws IOException {
        resp.setContentType("application/json");
        resp.setCharacterEncoding("UTF-8");
        resp.setHeader("Cache-Control", "no-store");

        String requestId = UUID.randomUUID().toString();
        User user = (User) req.getSession().getAttribute("user");

        try {
            BookingRequest booking = BookingRequest.parse(
                    req.getReader().lines().collect(Collectors.joining("\n")), () -> UUID.randomUUID().toString());

            if (!restaurants.isSlotOffered(booking.restaurantId(), booking.slotId())) {
                write(resp, HttpServletResponse.SC_CONFLICT, failure(
                        "That time is not available at this restaurant.", "SLOT_UNAVAILABLE", requestId));
                return;
            }

            String commandId = "book-" + user.getId() + "-" + booking.token();
            JsonObject command = new JsonObject();
            command.addProperty("request_id", commandId);
            command.addProperty("operation", "book");
            command.addProperty("actor_id", user.getId());
            command.addProperty("restaurant_id", booking.restaurantId());
            command.addProperty("slot_id", booking.slotId());
            command.addProperty("guests", booking.guests());
            if (booking.tableId() != null) {
                command.addProperty("table_id", booking.tableId());
            }

            CommandResult result = CommandPublisher.getInstance()
                    .call(booking.restaurantId(), commandId, command, CommandPublisher.replyTimeoutMs());
            respond(resp, result, commandId);
        } catch (AvailabilityRequest.InvalidRequestException e) {
            write(resp, HttpServletResponse.SC_BAD_REQUEST, ApiResponse.error(e.getMessage(), requestId));
        } catch (SQLException | IllegalStateException e) {
            System.out.println("[gatherseat.bookings]: booking failed: " + e.getMessage());
            write(resp, HttpServletResponse.SC_SERVICE_UNAVAILABLE,
                    ApiResponse.error("The service is temporarily unavailable. Please try again.", requestId));
        }
    }

    private void respond(HttpServletResponse resp, CommandResult result, String commandId) throws IOException {
        switch (result.kind()) {
            case SUCCESS -> write(resp, HttpServletResponse.SC_CREATED, new ApiResponse<>(true,
                    "Booking confirmed.", commandId,
                    new BookingData("CONFIRMED", commandId, result.reservationId(), result.replyLong("table_id"))));
            case UNKNOWN -> write(resp, HttpServletResponse.SC_ACCEPTED, new ApiResponse<>(true,
                    "We could not confirm the booking yet. Please check again in a moment.", commandId,
                    new BookingData("UNKNOWN", commandId, null)));
            case REJECTED -> {
                String code = result.code() == null ? "REJECTED" : result.code();
                System.out.println("[gatherseat.bookings]: booking refused: " + code
                        + (result.message() == null ? "" : " " + result.message()));
                write(resp, HttpServletResponse.SC_CONFLICT, failure(messageFor(code), code, commandId));
            }
            case UNAVAILABLE -> write(resp, HttpServletResponse.SC_SERVICE_UNAVAILABLE,
                    ApiResponse.error("Booking is temporarily unavailable. Please try again.", commandId));
        }
    }

    /** What the customer reads for each refusal. */
    static String messageFor(String code) {
        return switch (code) {
            case "NO_TABLE" -> "No table is free for that many guests at this time.";
            case "MEMBER_SLOT_CONFLICT" -> "You already have a booking at this time.";
            case "SLOT_UNAVAILABLE" -> "That time is not available at this restaurant.";
            case "CONFLICT" -> "Someone just took that table. Please try again.";
            case "TABLE_TAKEN" -> "Someone just booked that table. Choose another one, or let us pick the best free table.";
            case "TABLE_UNSUITABLE" -> "That table cannot seat your party. Choose another one.";
            default -> "This booking could not be made.";
        };
    }

    /** An error response that also carries the outcome code, so the page can react (for example refresh). */
    private static ApiResponse<BookingData> failure(String message, String code, String requestId) {
        return new ApiResponse<>(false, message, requestId, new BookingData(code, requestId, null));
    }

    private void write(HttpServletResponse resp, int status, ApiResponse<?> body) throws IOException {
        resp.setStatus(status);
        resp.getWriter().write(gson.toJson(body));
    }
}
