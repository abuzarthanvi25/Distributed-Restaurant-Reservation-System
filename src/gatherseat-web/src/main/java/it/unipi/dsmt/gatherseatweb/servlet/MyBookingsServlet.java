package it.unipi.dsmt.gatherseatweb.servlet;

import com.google.gson.Gson;
import it.unipi.dsmt.gatherseatweb.db.BookingDao;
import it.unipi.dsmt.gatherseatweb.dto.ApiResponse;
import it.unipi.dsmt.gatherseatweb.model.Booking;
import it.unipi.dsmt.gatherseatweb.model.User;

import jakarta.servlet.annotation.WebServlet;
import jakarta.servlet.http.HttpServlet;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;

import java.io.IOException;
import java.sql.SQLException;
import java.util.List;
import java.util.UUID;

/**
 * GET /api/my-bookings: the signed-in customer's own reservations plus confirmed group reservations
 * in which the customer is an accepted group member (marked with owned=false, shared=true, canCancel=false).
 * The customer id always comes from the server-side session; any request parameter is ignored.
 * Access is limited to customers by AuthFilter / AccessPolicy.
 */
@WebServlet("/api/my-bookings")
public class MyBookingsServlet extends HttpServlet {

    private final Gson gson = new Gson();
    private final BookingDao bookings;

    public MyBookingsServlet() {
        this(new BookingDao());
    }

    MyBookingsServlet(BookingDao bookings) {
        this.bookings = bookings;
    }

    @Override
    protected void doGet(HttpServletRequest req, HttpServletResponse resp) throws IOException {
        String requestId = UUID.randomUUID().toString();
        User user = (User) req.getSession().getAttribute("user");

        resp.setContentType("application/json");
        resp.setCharacterEncoding("UTF-8");
        resp.setHeader("Cache-Control", "no-store");

        try {
            List<Booking> list = bookings.findByCustomer(user.getId());
            resp.setStatus(HttpServletResponse.SC_OK);
            resp.getWriter().write(gson.toJson(ApiResponse.success("OK", requestId, list)));
        } catch (SQLException | IllegalStateException e) {
            System.out.println("[gatherseat.bookings]: could not load bookings: " + e.getMessage());
            resp.setStatus(HttpServletResponse.SC_SERVICE_UNAVAILABLE);
            resp.getWriter().write(gson.toJson(
                    ApiResponse.error("Could not load your bookings. Please try again.", requestId)));
        }
    }
}
