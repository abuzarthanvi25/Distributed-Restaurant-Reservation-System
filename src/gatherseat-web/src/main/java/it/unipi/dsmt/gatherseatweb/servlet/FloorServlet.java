package it.unipi.dsmt.gatherseatweb.servlet;

import com.google.gson.Gson;
import it.unipi.dsmt.gatherseatweb.db.FloorDao;
import it.unipi.dsmt.gatherseatweb.dto.ApiResponse;
import it.unipi.dsmt.gatherseatweb.model.FloorPlan;
import it.unipi.dsmt.gatherseatweb.model.User;
import it.unipi.dsmt.gatherseatweb.service.AvailabilityRequest;
import it.unipi.dsmt.gatherseatweb.service.FloorRequest;

import jakarta.servlet.annotation.WebServlet;
import jakarta.servlet.http.HttpServlet;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;

import java.io.IOException;
import java.sql.SQLException;
import java.util.Optional;
import java.util.UUID;

/**
 * GET /api/floor?restaurantId=N&slotId=N&guests=N: the restaurant's areas and tables for one upcoming slot, each
 * table marked free, too small, taken or yours. Read-only and advisory (read straight from MySQL); booking still
 * goes through the worker. The customer id comes from the session only. Customers only (AccessPolicy).
 */
@WebServlet("/api/floor")
public class FloorServlet extends HttpServlet {

    private final Gson gson = new Gson();
    private final FloorDao floors = new FloorDao();

    @Override
    protected void doGet(HttpServletRequest req, HttpServletResponse resp) throws IOException {
        String requestId = UUID.randomUUID().toString();
        resp.setContentType("application/json");
        resp.setCharacterEncoding("UTF-8");
        resp.setHeader("Cache-Control", "no-store");

        User user = (User) req.getSession().getAttribute("user");
        try {
            FloorRequest request = FloorRequest.parse(
                    req.getParameter("restaurantId"), req.getParameter("slotId"), req.getParameter("guests"));
            Optional<FloorPlan> plan =
                    floors.load(user.getId(), request.restaurantId(), request.slotId(), request.guests());
            if (plan.isEmpty()) {
                write(resp, HttpServletResponse.SC_NOT_FOUND,
                        ApiResponse.error("That time is not offered here any more.", requestId));
                return;
            }
            write(resp, HttpServletResponse.SC_OK, ApiResponse.success("OK", requestId, plan.get()));
        } catch (AvailabilityRequest.InvalidRequestException e) {
            write(resp, HttpServletResponse.SC_BAD_REQUEST, ApiResponse.error(e.getMessage(), requestId));
        } catch (SQLException | IllegalStateException e) {
            System.out.println("[gatherseat.floor]: could not load the floor plan: " + e.getMessage());
            write(resp, HttpServletResponse.SC_SERVICE_UNAVAILABLE,
                    ApiResponse.error("Could not load the tables. Please try again.", requestId));
        }
    }

    private void write(HttpServletResponse resp, int status, ApiResponse<?> body) throws IOException {
        resp.setStatus(status);
        resp.getWriter().write(gson.toJson(body));
    }
}
