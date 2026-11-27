package it.unipi.dsmt.gatherseatweb.servlet;

import com.google.gson.Gson;

import it.unipi.dsmt.gatherseatweb.db.RestaurantDao;
import it.unipi.dsmt.gatherseatweb.dto.ApiResponse;
import it.unipi.dsmt.gatherseatweb.model.Restaurant;

import jakarta.servlet.annotation.WebServlet;
import jakarta.servlet.http.HttpServlet;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;

import java.io.IOException;
import java.sql.SQLException;
import java.util.List;
import java.util.UUID;

/** GET /api/restaurants: the restaurants stored in the database (id, name, city). Customers only. */
@WebServlet("/api/restaurants")
public class RestaurantServlet extends HttpServlet {

    private final Gson gson = new Gson();
    private final RestaurantDao restaurants = new RestaurantDao();

    @Override
    protected void doGet(
            HttpServletRequest request,
            HttpServletResponse response
    ) throws IOException {

        String requestId = UUID.randomUUID().toString();

        response.setContentType("application/json");
        response.setCharacterEncoding("UTF-8");

        try {
            List<Restaurant> list = restaurants.findAll();
            response.setStatus(HttpServletResponse.SC_OK);
            response.getWriter().write(gson.toJson(
                    ApiResponse.success("Restaurants retrieved successfully", requestId, list)));
        } catch (SQLException | IllegalStateException e) {
            System.out.println("[gatherseat.restaurants]: could not load restaurants: " + e.getMessage());
            response.setStatus(HttpServletResponse.SC_SERVICE_UNAVAILABLE);
            response.getWriter().write(gson.toJson(
                    ApiResponse.error("Could not load restaurants. Please try again.", requestId)));
        }
    }
}
