package it.unipi.dsmt.gatherseatweb.messaging;

import com.google.gson.JsonArray;
import com.google.gson.JsonElement;
import com.google.gson.JsonObject;
import com.google.gson.JsonParser;

import java.nio.charset.StandardCharsets;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.Map;
import java.util.Optional;
import java.util.Set;

/**
 * Turns a "group_changed" event from the broker into what a browser may see, and drops repeats.
 *
 * The broker delivers each event at least once, so the same event_id can arrive twice. The payload lists the
 * group members in user_ids: that is routing information, so it is removed before anything goes to a browser.
 * The browser gets only {"type":"group_changed","groupId":7,"status":"CONFIRMED"}. It is an invalidation: the
 * page refetches the current state, and status may already be out of date.
 */
public final class GroupEventRouter {

    public static final String TYPE = "group_changed";

    /** Who should receive an event, and the text to send them. */
    public record Routed(String eventId, Set<Long> userIds, String browserJson) {
    }

    private final int memory;
    private final Map<String, Boolean> seen;

    /** @param memory how many recent event ids to remember for duplicate detection */
    public GroupEventRouter(int memory) {
        this.memory = memory;
        this.seen = new LinkedHashMap<>(16, 0.75f, false) {
            @Override
            protected boolean removeEldestEntry(Map.Entry<String, Boolean> eldest) {
                return size() > GroupEventRouter.this.memory;
            }
        };
    }

    /**
     * Empty when the body is not a usable group_changed event, has no recipients, or was already routed.
     * Never throws: a bad message must not stop the consumer.
     */
    public synchronized Optional<Routed> route(byte[] body) {
        final JsonObject event;
        try {
            event = JsonParser.parseString(new String(body, StandardCharsets.UTF_8)).getAsJsonObject();
        } catch (RuntimeException e) {
            return Optional.empty();
        }
        if (!TYPE.equals(string(event, "type")) || !event.has("group_id") || !event.get("group_id").isJsonPrimitive()) {
            return Optional.empty();
        }
        String eventId = string(event, "event_id");
        Set<Long> users = recipients(event.get("user_ids"));
        if (eventId == null || users.isEmpty()) {
            return Optional.empty();
        }
        if (seen.put(eventId, Boolean.TRUE) != null) {
            return Optional.empty();
        }

        JsonObject browser = new JsonObject();
        browser.addProperty("type", TYPE);
        browser.add("groupId", event.get("group_id"));
        String status = string(event, "status");
        if (status != null) {
            browser.addProperty("status", status);
        }
        return Optional.of(new Routed(eventId, users, browser.toString()));
    }

    private static Set<Long> recipients(JsonElement element) {
        Set<Long> ids = new LinkedHashSet<>();
        if (element == null || !element.isJsonArray()) {
            return ids;
        }
        JsonArray array = element.getAsJsonArray();
        for (JsonElement item : array) {
            try {
                ids.add(item.getAsLong());
            } catch (RuntimeException ignored) {
                // skip an entry that is not a number
            }
        }
        return ids;
    }

    private static String string(JsonObject object, String name) {
        JsonElement value = object.get(name);
        return value != null && value.isJsonPrimitive() ? value.getAsString() : null;
    }
}
