package it.unipi.dsmt.gatherseatweb.servlet;

import com.google.gson.Gson;
import com.google.gson.JsonObject;
import it.unipi.dsmt.gatherseatweb.db.Database;
import it.unipi.dsmt.gatherseatweb.dto.ApiResponse;
import it.unipi.dsmt.gatherseatweb.messaging.ErlangHealthClient;

import jakarta.servlet.annotation.WebServlet;
import jakarta.servlet.http.HttpServlet;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;

import java.io.IOException;
import java.util.UUID;

/**
 * GET /api/health: overall status of the web app and what it depends on.
 *
 *   status UP        database reachable and every Erlang worker ready          HTTP 200
 *   status DEGRADED  database reachable, but the Erlang side is not fully up   HTTP 200
 *                    (the web app still works, only booking commands such as cancel are affected)
 *   status DOWN      database unreachable                                      HTTP 503
 *
 * data.database  { up }
 * data.erlang    the Erlang worker's own report: status, node, nodes, workers { expected, alive, ready,
 *                details[] with restaurant id, queue, pid, AMQP/DB connection, consuming, processed ... },
 *                plus "reachable". See src/erlang (gw_health).
 */
@WebServlet("/api/health")
public class HealthServlet extends HttpServlet {

    private final Gson gson = new Gson();

    @Override
    protected void doGet(
            HttpServletRequest request,
            HttpServletResponse response
    ) throws IOException {

        String requestId = UUID.randomUUID().toString();

        boolean dbUp = Database.isUp();
        JsonObject erlang = ErlangHealthClient.check();
        boolean erlangUp = "UP".equals(erlang.get("status").getAsString());

        String status = !dbUp ? "DOWN" : erlangUp ? "UP" : "DEGRADED";

        JsonObject database = new JsonObject();
        database.addProperty("up", dbUp);

        JsonObject data = new JsonObject();
        data.addProperty("status", status);
        data.add("database", database);
        data.add("erlang", erlang);

        String message = switch (status) {
            case "UP" -> "GatherSeat is running";
            case "DEGRADED" -> "GatherSeat is running, but the Erlang worker is not fully up";
            default -> "GatherSeat is running but the database is unreachable";
        };

        ApiResponse<JsonObject> result = new ApiResponse<>(!"DOWN".equals(status), message, requestId, data);

        response.setStatus("DOWN".equals(status)
                ? HttpServletResponse.SC_SERVICE_UNAVAILABLE : HttpServletResponse.SC_OK);
        response.setContentType("application/json");
        response.setCharacterEncoding("UTF-8");
        response.setHeader("Cache-Control", "no-store");

        response.getWriter().write(gson.toJson(result));
    }
}
