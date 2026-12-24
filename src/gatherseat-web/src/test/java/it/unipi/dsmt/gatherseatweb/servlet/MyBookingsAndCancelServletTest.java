package it.unipi.dsmt.gatherseatweb.servlet;

import com.google.gson.JsonArray;
import com.google.gson.JsonObject;
import com.google.gson.JsonParser;
import it.unipi.dsmt.gatherseatweb.db.BookingDao;
import it.unipi.dsmt.gatherseatweb.messaging.CommandResult;
import it.unipi.dsmt.gatherseatweb.model.Booking;
import it.unipi.dsmt.gatherseatweb.model.User;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import jakarta.servlet.http.HttpSession;
import org.junit.jupiter.api.Test;

import java.io.BufferedReader;
import java.io.PrintWriter;
import java.io.StringReader;
import java.io.StringWriter;
import java.lang.reflect.Proxy;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;
import java.util.Optional;
import java.util.concurrent.atomic.AtomicInteger;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

class MyBookingsAndCancelServletTest {

    private static final class StubBookingDao extends BookingDao {
        private final List<Booking> listResult;
        private final Optional<Booking> ownedResult;

        StubBookingDao(List<Booking> listResult, Optional<Booking> ownedResult) {
            this.listResult = listResult;
            this.ownedResult = ownedResult;
        }

        @Override
        public List<Booking> findByCustomer(long customerId) {
            return listResult;
        }

        @Override
        public Optional<Booking> findOwned(long customerId, long reservationId) {
            return ownedResult;
        }
    }

    @Test
    void myBookingsApiDistinguishesOwnedAndSharedReservations() throws Exception {
        Booking ownedConfirmed = new Booking(
                10L, Booking.STATUS_CONFIRMED, 2, 1L, "GatherSeat Pisa", "Pisa",
                100L, "2027-01-10T19:00", "2027-01-10T21:00", true, null, null);
        Booking sharedGroup = new Booking(
                20L, Booking.STATUS_CONFIRMED, 3, 2L, "GatherSeat London", "London",
                102L, "2027-01-12T19:00", "2027-01-12T21:00", false, 500L, "Alice");
        Booking ownedCancelled = new Booking(
                11L, Booking.STATUS_CANCELLED, 2, 1L, "GatherSeat Pisa", "Pisa",
                101L, "2027-01-11T19:00", "2027-01-11T21:00", true, null, null);

        MyBookingsServlet servlet = new MyBookingsServlet(
                new StubBookingDao(List.of(ownedConfirmed, sharedGroup, ownedCancelled), Optional.empty()));
        User bob = new User(2L, "Bob", "bob@gatherseat.test", User.ROLE_CUSTOMER);

        HttpCapture cap = capture();
        servlet.doGet(mockRequest(bob, null, ""), cap.response);

        assertEquals(HttpServletResponse.SC_OK, cap.status.get());
        JsonObject body = JsonParser.parseString(cap.body.toString()).getAsJsonObject();
        assertTrue(body.get("success").getAsBoolean());
        JsonArray data = body.getAsJsonArray("data");
        assertEquals(3, data.size());

        JsonObject first = data.get(0).getAsJsonObject();
        assertEquals(10L, first.get("id").getAsLong());
        assertTrue(first.get("owned").getAsBoolean());
        assertFalse(first.get("shared").getAsBoolean());
        assertTrue(first.get("canCancel").getAsBoolean());

        JsonObject second = data.get(1).getAsJsonObject();
        assertEquals(20L, second.get("id").getAsLong());
        assertFalse(second.get("owned").getAsBoolean());
        assertTrue(second.get("shared").getAsBoolean());
        assertFalse(second.get("canCancel").getAsBoolean());
        assertEquals(500L, second.get("groupId").getAsLong());
        assertEquals("Alice", second.get("organizerName").getAsString());

        JsonObject third = data.get(2).getAsJsonObject();
        assertEquals(11L, third.get("id").getAsLong());
        assertTrue(third.get("owned").getAsBoolean());
        assertFalse(third.get("canCancel").getAsBoolean());
    }

    @Test
    void sharedMemberCannotCancelReservationThroughCancelEndpoint() throws Exception {
        List<JsonObject> publishedCommands = new ArrayList<>();
        CancelBookingServlet servlet = new CancelBookingServlet(
                new StubBookingDao(List.of(), Optional.empty()),
                (restaurantId, reqId, cmd, timeout) -> {
                    publishedCommands.add(cmd);
                    return CommandResult.success("CANCELLED", null, null);
                });
        User acceptedMember = new User(2L, "Bob", "bob@gatherseat.test", User.ROLE_CUSTOMER);

        HttpCapture cap = capture();
        servlet.doPost(mockRequest(acceptedMember, "/20/cancel", "{\"requestId\":\"abcd1234-ef56\"}"), cap.response);

        assertEquals(HttpServletResponse.SC_NOT_FOUND, cap.status.get());
        assertTrue(publishedCommands.isEmpty(), "Cancel command must not be published for non-owner");
    }

    @Test
    void ownerCanCancelConfirmedReservationAndCommandCarriesOwnerActorId() throws Exception {
        Booking owned = new Booking(
                20L, Booking.STATUS_CONFIRMED, 3, 2L, "GatherSeat London", "London",
                102L, "2027-01-12T19:00", "2027-01-12T21:00", true, 500L, "Alice");
        List<JsonObject> publishedCommands = new ArrayList<>();
        CancelBookingServlet servlet = new CancelBookingServlet(
                new StubBookingDao(List.of(owned), Optional.of(owned)),
                (restaurantId, reqId, cmd, timeout) -> {
                    publishedCommands.add(cmd);
                    return CommandResult.success("CANCELLED", null, null);
                });
        User organizer = new User(1L, "Alice", "alice@gatherseat.test", User.ROLE_CUSTOMER);

        HttpCapture cap = capture();
        servlet.doPost(mockRequest(organizer, "/20/cancel", "{\"requestId\":\"abcd1234-ef56\"}"), cap.response);

        assertEquals(HttpServletResponse.SC_OK, cap.status.get());
        assertEquals(1, publishedCommands.size());
        assertEquals(1L, publishedCommands.get(0).get("actor_id").getAsLong());
        assertEquals(20L, publishedCommands.get(0).get("reservation_id").getAsLong());
        assertEquals("cancel", publishedCommands.get(0).get("operation").getAsString());
    }

    @Test
    void ownerCancellingAlreadyCancelledBookingReturnsAlreadyCancelledWithoutPublishing() throws Exception {
        Booking cancelled = new Booking(
                21L, Booking.STATUS_CANCELLED, 2, 2L, "GatherSeat London", "London",
                103L, "2027-01-13T19:00", "2027-01-13T21:00", true, 502L, "Alice");
        List<JsonObject> publishedCommands = new ArrayList<>();
        CancelBookingServlet servlet = new CancelBookingServlet(
                new StubBookingDao(List.of(cancelled), Optional.of(cancelled)),
                (restaurantId, reqId, cmd, timeout) -> {
                    publishedCommands.add(cmd);
                    return CommandResult.success("CANCELLED", null, null);
                });
        User organizer = new User(1L, "Alice", "alice@gatherseat.test", User.ROLE_CUSTOMER);

        HttpCapture cap = capture();
        servlet.doPost(mockRequest(organizer, "/21/cancel", "{}"), cap.response);

        assertEquals(HttpServletResponse.SC_OK, cap.status.get());
        assertTrue(publishedCommands.isEmpty());
        JsonObject body = JsonParser.parseString(cap.body.toString()).getAsJsonObject();
        assertEquals("ALREADY_CANCELLED", body.getAsJsonObject("data").get("outcome").getAsString());
    }

    @Test
    void myBookingsFrontendHidesCancelButtonForSharedReservations() throws Exception {
        String js = Files.readString(
                Path.of("src", "main", "webapp", "assets", "js", "pages", "my-bookings.js"),
                StandardCharsets.UTF_8);
        assertTrue(js.contains("function isShared(b)"));
        assertTrue(js.contains("function canCancel(b)"));
        assertTrue(js.contains("if (canCancel(b))"));
        assertTrue(js.contains("Shared group"));
    }

    private record HttpCapture(HttpServletResponse response, AtomicInteger status, StringWriter body) {}

    private static HttpCapture capture() {
        AtomicInteger status = new AtomicInteger(200);
        StringWriter body = new StringWriter();
        PrintWriter writer = new PrintWriter(body);
        HttpServletResponse resp = (HttpServletResponse) Proxy.newProxyInstance(
                HttpServletResponse.class.getClassLoader(),
                new Class<?>[]{HttpServletResponse.class},
                (proxy, method, args) -> switch (method.getName()) {
                    case "setStatus" -> {
                        status.set((Integer) args[0]);
                        yield null;
                    }
                    case "getWriter" -> writer;
                    case "setContentType", "setCharacterEncoding", "setHeader" -> null;
                    default -> null;
                });
        return new HttpCapture(resp, status, body);
    }

    private static HttpServletRequest mockRequest(User user, String pathInfo, String requestBody) {
        HttpSession session = (HttpSession) Proxy.newProxyInstance(
                HttpSession.class.getClassLoader(),
                new Class<?>[]{HttpSession.class},
                (proxy, method, args) -> "getAttribute".equals(method.getName()) && "user".equals(args[0]) ? user : null);

        return (HttpServletRequest) Proxy.newProxyInstance(
                HttpServletRequest.class.getClassLoader(),
                new Class<?>[]{HttpServletRequest.class},
                (proxy, method, args) -> switch (method.getName()) {
                    case "getSession" -> session;
                    case "getPathInfo" -> pathInfo;
                    case "getReader" -> new BufferedReader(new StringReader(requestBody));
                    default -> null;
                });
    }
}
