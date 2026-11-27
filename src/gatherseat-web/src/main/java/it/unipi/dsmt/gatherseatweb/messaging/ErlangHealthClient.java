package it.unipi.dsmt.gatherseatweb.messaging;

import com.google.gson.JsonObject;
import com.google.gson.JsonParser;

import java.io.IOException;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.time.Duration;

/**
 * Asks the Erlang worker for its status (GET /health on the worker, default http://127.0.0.1:8090/health).
 * Set GATHERSEAT_ERLANG_HEALTH_URL to point somewhere else.
 *
 * The result is the worker's own report (status, node, nodes, workers with their connection state) plus a
 * "reachable" flag. If the worker cannot be reached or answers nonsense, the result has reachable=false,
 * status DOWN and a short error text, so callers never have to handle an exception.
 */
public final class ErlangHealthClient {

    private static final String DEFAULT_URL = "http://127.0.0.1:8090/health";

    private static final HttpClient HTTP = HttpClient.newBuilder()
            .connectTimeout(Duration.ofSeconds(1))
            .build();

    private ErlangHealthClient() {
    }

    public static JsonObject check() {
        try {
            HttpRequest request = HttpRequest.newBuilder(URI.create(url()))
                    .timeout(Duration.ofSeconds(2))
                    .header("Accept", "application/json")
                    .GET()
                    .build();
            // The worker answers 503 with a JSON body when it is DOWN, so the body matters, not the code.
            HttpResponse<String> response = HTTP.send(request, HttpResponse.BodyHandlers.ofString());
            JsonObject report = JsonParser.parseString(response.body()).getAsJsonObject();
            if (!report.has("status")) {
                return unreachable("Unexpected answer from the Erlang worker.");
            }
            report.addProperty("reachable", true);
            return report;
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            return unreachable("Interrupted while contacting the Erlang worker.");
        } catch (IOException | RuntimeException e) {
            return unreachable(describe(e));
        }
    }

    private static JsonObject unreachable(String error) {
        JsonObject result = new JsonObject();
        result.addProperty("reachable", false);
        result.addProperty("status", "DOWN");
        result.addProperty("error", error);
        return result;
    }

    private static String describe(Exception e) {
        String message = e.getMessage();
        return "Cannot reach the Erlang worker: " + (message == null || message.isBlank()
                ? e.getClass().getSimpleName() : message);
    }

    private static String url() {
        String v = System.getenv("GATHERSEAT_ERLANG_HEALTH_URL");
        return (v == null || v.isEmpty()) ? DEFAULT_URL : v;
    }
}
