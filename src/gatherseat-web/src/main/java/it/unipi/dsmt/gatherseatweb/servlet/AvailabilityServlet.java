package it.unipi.dsmt.gatherseatweb.servlet;

import com.google.gson.Gson;
import it.unipi.dsmt.gatherseatweb.db.RestaurantDao;
import it.unipi.dsmt.gatherseatweb.dto.ApiResponse;
import it.unipi.dsmt.gatherseatweb.model.RestaurantAvailability;
import it.unipi.dsmt.gatherseatweb.model.User;
import it.unipi.dsmt.gatherseatweb.service.AvailabilityRequest;

import jakarta.servlet.annotation.WebServlet;
import jakarta.servlet.http.HttpServlet;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;

import java.io.IOException;
import java.sql.SQLException;
import java.time.LocalDate;
import java.util.List;
import java.util.UUID;

/**
 * GET /api/availability?date=YYYY-MM-DD&guests=N: every restaurant with its dining slots on that day and, for
 * each slot, whether it is open, full, too small for the party, or already booked by the signed-in customer.
 * Both parameters are optional (date: first day with an upcoming slot, guests: 2).
 *
 * The result is advisory: it is read straight from MySQL, so another customer can still take a table before
 * a booking command is processed. The customer id comes from the session only. Customers only (AccessPolicy).
 */
@WebServlet("/api/availability")
public class AvailabilityServlet extends HttpServlet {

    /** Body of the "data" field in the response. */
    static final class Result {
        final String date;
        final int guests;
        final List<RestaurantAvailability> restaurants;

        Result(String date, int guests, List<RestaurantAvailability> restaurants) {
            this.date = date;
            this.guests = guests;
            this.restaurants = restaurants;
        }
    }

    private final Gson gson = new Gson();
    private final RestaurantDao restaurants = new RestaurantDao();

    @Override
    protected void doGet(HttpServletRequest req, HttpServletResponse resp) throws IOException {
        String requestId = UUID.randomUUID().toString();
        resp.setContentType("application/json");
        resp.setCharacterEncoding("UTF-8");
        resp.setHeader("Cache-Control", "no-store");

        User user = (User) req.getSession().getAttribute("user");
        try {
            AvailabilityRequest search = AvailabilityRequest.parse(
                    req.getParameter("date"), req.getParameter("guests"), LocalDate.now(), this::earliestDate);
            List<RestaurantAvailability> list =
                    restaurants.findAvailability(user.getId(), search.date(), search.guests());
            write(resp, HttpServletResponse.SC_OK, ApiResponse.success("OK", requestId,
                    new Result(search.date().toString(), search.guests(), list)));
        } catch (AvailabilityRequest.InvalidRequestException e) {
            write(resp, HttpServletResponse.SC_BAD_REQUEST, ApiResponse.error(e.getMessage(), requestId));
        } catch (SQLException | IllegalStateException e) {
            System.out.println("[gatherseat.availability]: could not load availability: " + e.getMessage());
            write(resp, HttpServletResponse.SC_SERVICE_UNAVAILABLE,
                    ApiResponse.error("Could not load availability. Please try again.", requestId));
        }
    }

    private LocalDate earliestDate() {
        try {
            return restaurants.earliestSlotDate();
        } catch (SQLException e) {
            throw new IllegalStateException(e);
        }
    }

    private void write(HttpServletResponse resp, int status, ApiResponse<?> body) throws IOException {
        resp.setStatus(status);
        resp.getWriter().write(gson.toJson(body));
    }
}
