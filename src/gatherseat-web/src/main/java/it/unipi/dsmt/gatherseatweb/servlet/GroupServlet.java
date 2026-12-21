package it.unipi.dsmt.gatherseatweb.servlet;

import com.google.gson.Gson;
import com.google.gson.JsonArray;
import com.google.gson.JsonObject;
import it.unipi.dsmt.gatherseatweb.db.GroupDao;
import it.unipi.dsmt.gatherseatweb.db.RestaurantDao;
import it.unipi.dsmt.gatherseatweb.dto.ApiResponse;
import it.unipi.dsmt.gatherseatweb.messaging.CommandPublisher;
import it.unipi.dsmt.gatherseatweb.messaging.CommandResult;
import it.unipi.dsmt.gatherseatweb.model.GroupBooking;
import it.unipi.dsmt.gatherseatweb.model.User;
import it.unipi.dsmt.gatherseatweb.service.AvailabilityRequest;
import it.unipi.dsmt.gatherseatweb.service.GroupAction;
import it.unipi.dsmt.gatherseatweb.service.GroupRequest;

import jakarta.servlet.annotation.WebServlet;
import jakarta.servlet.http.HttpServlet;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;

import java.io.IOException;
import java.sql.SQLException;
import java.util.List;
import java.util.Locale;
import java.util.Optional;
import java.util.UUID;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import java.util.stream.Collectors;

/**
 * Group bookings: a customer holds a table for friends, they respond, and the organizer confirms.
 *
 *   GET  /api/groups                    the customer's groups (organizer or invitee), newest first
 *   GET  /api/groups/{id}               one group with its members (404 when the customer is not in it)
 *   POST /api/groups                    hold a table. Body {restaurantId, slotId, invitees: [emails], requestId?}
 *   POST /api/groups/{id}/respond       an invitee answers. Body {response: "accept" | "decline", requestId?}
 *   POST /api/groups/{id}/confirm       the organizer confirms with the members who accepted. Body {requestId?}
 *   POST /api/groups/{id}/cancel        the organizer releases a pending hold. Body {requestId?}
 *
 * Like bookings, the servlet never changes the database. It validates, checks (read-only) that the customer may
 * address the group, sends a command through RabbitMQ and reports what the worker answered:
 *   201 outcome GROUP_CREATED                   the table is held (create)
 *   200 outcome RESPONDED | GROUP_CONFIRMED | GROUP_CANCELLED
 *   202 outcome UNKNOWN                         no reply in time; send the same requestId again to find out
 *   400                                         invalid request
 *   404                                         no such group, or the customer is not in it
 *   409 outcome NO_TABLE, TABLE_TAKEN, TABLE_UNSUITABLE, UNKNOWN_INVITEE, MEMBER_SLOT_CONFLICT, SLOT_UNAVAILABLE, GROUP_EXPIRED,
 *               GROUP_CLOSED, NOT_INVITED, NOT_ORGANIZER, CONFLICT, REJECTED
 *   503                                         the command could not be delivered
 *
 * The customer id always comes from the session. The request id sent to the worker is
 * "g<operation>-[<group id>-]<customer id>-<token>" (create and confirm are idempotent per request id).
 */
@WebServlet("/api/groups/*")
public class GroupServlet extends HttpServlet {

    private static final Pattern GROUP_PATH = Pattern.compile("^/(\\d{1,18})$");
    private static final Pattern ACTION_PATH = Pattern.compile("^/(\\d{1,18})/(respond|confirm|cancel)$");

    /** Body of the "data" field of a command response. */
    static final class GroupData {
        final String outcome;
        final String requestId;
        final Long groupId;
        final Long reservationId;
        final Long guests;

        GroupData(String outcome, String requestId, Long groupId, Long reservationId, Long guests) {
            this.outcome = outcome;
            this.requestId = requestId;
            this.groupId = groupId;
            this.reservationId = reservationId;
            this.guests = guests;
        }
    }

    private final Gson gson = new Gson();
    private final GroupDao groups = new GroupDao();
    private final RestaurantDao restaurants = new RestaurantDao();

    // ---- reads ----

    @Override
    protected void doGet(HttpServletRequest req, HttpServletResponse resp) throws IOException {
        prepare(resp);
        String requestId = UUID.randomUUID().toString();
        User user = (User) req.getSession().getAttribute("user");
        String path = req.getPathInfo() == null ? "" : req.getPathInfo();

        try {
            if (path.isEmpty() || path.equals("/")) {
                List<GroupBooking> list = groups.findByMember(user.getId());
                write(resp, HttpServletResponse.SC_OK, ApiResponse.success("OK", requestId, list));
                return;
            }
            Matcher m = GROUP_PATH.matcher(path);
            if (!m.matches()) {
                write(resp, HttpServletResponse.SC_NOT_FOUND, ApiResponse.error("Not found.", requestId));
                return;
            }
            Optional<GroupBooking> group = groups.findForMember(user.getId(), Long.parseLong(m.group(1)));
            if (group.isEmpty()) {
                write(resp, HttpServletResponse.SC_NOT_FOUND, ApiResponse.error("Group not found.", requestId));
                return;
            }
            write(resp, HttpServletResponse.SC_OK, ApiResponse.success("OK", requestId, group.get()));
        } catch (SQLException | IllegalStateException e) {
            System.out.println("[gatherseat.groups]: could not load groups: " + e.getMessage());
            write(resp, HttpServletResponse.SC_SERVICE_UNAVAILABLE,
                    ApiResponse.error("Could not load your groups. Please try again.", requestId));
        }
    }

    // ---- commands ----

    @Override
    protected void doPost(HttpServletRequest req, HttpServletResponse resp) throws IOException {
        prepare(resp);
        String requestId = UUID.randomUUID().toString();
        User user = (User) req.getSession().getAttribute("user");
        String path = req.getPathInfo() == null ? "" : req.getPathInfo();
        String body = req.getReader().lines().collect(Collectors.joining("\n"));

        try {
            if (path.isEmpty() || path.equals("/")) {
                create(resp, user, body, requestId);
                return;
            }
            Matcher m = ACTION_PATH.matcher(path);
            if (!m.matches()) {
                write(resp, HttpServletResponse.SC_NOT_FOUND, ApiResponse.error("Not found.", requestId));
                return;
            }
            act(resp, user, Long.parseLong(m.group(1)), m.group(2), body, requestId);
        } catch (AvailabilityRequest.InvalidRequestException e) {
            write(resp, HttpServletResponse.SC_BAD_REQUEST, ApiResponse.error(e.getMessage(), requestId));
        } catch (SQLException | IllegalStateException e) {
            System.out.println("[gatherseat.groups]: group command failed: " + e.getMessage());
            write(resp, HttpServletResponse.SC_SERVICE_UNAVAILABLE,
                    ApiResponse.error("The service is temporarily unavailable. Please try again.", requestId));
        }
    }

    private void create(HttpServletResponse resp, User user, String body, String requestId)
            throws IOException, SQLException, AvailabilityRequest.InvalidRequestException {
        GroupRequest group = GroupRequest.parse(body, () -> UUID.randomUUID().toString());

        String own = user.getEmail() == null ? "" : user.getEmail().trim().toLowerCase(Locale.ROOT);
        if (group.invitees().contains(own)) {
            throw new AvailabilityRequest.InvalidRequestException(
                    "You are the organizer, so leave your own email out.");
        }
        if (!restaurants.isSlotOffered(group.restaurantId(), group.slotId())) {
            write(resp, HttpServletResponse.SC_CONFLICT, failure(
                    "That time is not available at this restaurant.", "SLOT_UNAVAILABLE", requestId));
            return;
        }

        String commandId = "gcreate-" + user.getId() + "-" + group.token();
        JsonObject command = command(commandId, "group_create", user, group.restaurantId());
        command.addProperty("slot_id", group.slotId());
        if (group.tableId() != null) {
            command.addProperty("table_id", group.tableId());
        }
        JsonArray invitees = new JsonArray();
        group.invitees().forEach(invitees::add);
        command.add("invitees", invitees);

        CommandResult result = CommandPublisher.getInstance()
                .call(group.restaurantId(), commandId, command, CommandPublisher.replyTimeoutMs());
        respond(resp, result, commandId, null, HttpServletResponse.SC_CREATED, "Table held for your group.");
    }

    private void act(HttpServletResponse resp, User user, long groupId, String action, String body,
                     String requestId) throws IOException, SQLException,
            AvailabilityRequest.InvalidRequestException {
        GroupAction parsed = action.equals("respond")
                ? GroupAction.parseResponse(body, () -> UUID.randomUUID().toString())
                : GroupAction.parse(body, () -> UUID.randomUUID().toString());

        // Read-only check that the customer is in the group; it also gives the restaurant whose queue to use.
        Optional<GroupBooking> found = groups.findForMember(user.getId(), groupId);
        if (found.isEmpty()) {
            write(resp, HttpServletResponse.SC_NOT_FOUND, ApiResponse.error("Group not found.", requestId));
            return;
        }
        GroupBooking group = found.get();

        String commandId = "g" + action + "-" + groupId + "-" + user.getId() + "-" + parsed.token();
        JsonObject command = command(commandId, "group_" + action, user, group.getRestaurantId());
        command.addProperty("group_id", groupId);
        if (action.equals("respond")) {
            command.addProperty("response", parsed.response());
        }

        CommandResult result = CommandPublisher.getInstance()
                .call(group.getRestaurantId(), commandId, command, CommandPublisher.replyTimeoutMs());
        String success = switch (action) {
            case "respond" -> parsed.response().equals("accept") ? "You joined the group." : "You declined.";
            case "confirm" -> "Group booking confirmed.";
            default -> "Group cancelled and the table released.";
        };
        respond(resp, result, commandId, groupId, HttpServletResponse.SC_OK, success);
    }

    private static JsonObject command(String commandId, String operation, User user, long restaurantId) {
        JsonObject command = new JsonObject();
        command.addProperty("request_id", commandId);
        command.addProperty("operation", operation);
        command.addProperty("actor_id", user.getId());
        command.addProperty("restaurant_id", restaurantId);
        return command;
    }

    private void respond(HttpServletResponse resp, CommandResult result, String commandId, Long groupId,
                         int successStatus, String successMessage) throws IOException {
        switch (result.kind()) {
            case SUCCESS -> {
                Long id = result.replyLong("group_id") != null ? result.replyLong("group_id") : groupId;
                write(resp, successStatus, new ApiResponse<>(true, successMessage, commandId,
                        new GroupData(result.code(), commandId, id, result.reservationId(),
                                result.replyLong("guests"))));
            }
            case UNKNOWN -> write(resp, HttpServletResponse.SC_ACCEPTED, new ApiResponse<>(true,
                    "We could not confirm that yet. Please check again in a moment.", commandId,
                    new GroupData("UNKNOWN", commandId, groupId, null, null)));
            case REJECTED -> {
                String code = result.code() == null ? "REJECTED" : result.code();
                System.out.println("[gatherseat.groups]: group command refused: " + code
                        + (result.message() == null ? "" : " " + result.message()));
                write(resp, HttpServletResponse.SC_CONFLICT, new ApiResponse<>(false, messageFor(code), commandId,
                        new GroupData(code, commandId, groupId, null, null)));
            }
            case UNAVAILABLE -> write(resp, HttpServletResponse.SC_SERVICE_UNAVAILABLE,
                    ApiResponse.error("Group bookings are temporarily unavailable. Please try again.", commandId));
        }
    }

    /** What the customer reads for each refusal. Anything unexpected gets the generic text, never internals. */
    static String messageFor(String code) {
        return switch (code) {
            case "NO_TABLE" -> "No table is free for a party that size at this time.";
            case "UNKNOWN_INVITEE" -> "At least one email does not belong to a GatherSeat customer.";
            case "MEMBER_SLOT_CONFLICT" -> "You already have a booking or a group seat at this time.";
            case "SLOT_UNAVAILABLE" -> "That time is not available at this restaurant.";
            case "GROUP_EXPIRED" -> "The hold on this group's table has expired.";
            case "GROUP_CLOSED" -> "This group is already closed.";
            case "NOT_INVITED" -> "You are not invited to this group.";
            case "NOT_ORGANIZER" -> "Only the organizer can do that.";
            case "CONFLICT" -> "Someone just took that table. Please try again.";
            case "TABLE_TAKEN" -> "Someone just booked that table. Choose another one, or let us pick the best free table.";
            case "TABLE_UNSUITABLE" -> "That table cannot seat your whole group. Choose another one.";
            default -> "This group request could not be completed.";
        };
    }

    private static ApiResponse<GroupData> failure(String message, String code, String requestId) {
        return new ApiResponse<>(false, message, requestId, new GroupData(code, requestId, null, null, null));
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
