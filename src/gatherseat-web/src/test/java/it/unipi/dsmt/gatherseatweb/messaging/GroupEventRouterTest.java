package it.unipi.dsmt.gatherseatweb.messaging;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

import com.google.gson.JsonObject;
import com.google.gson.JsonParser;

import org.junit.jupiter.api.Test;

import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.Optional;
import java.util.Set;

class GroupEventRouterTest {

    private static byte[] body(String json) {
        return json.getBytes(StandardCharsets.UTF_8);
    }

    private static String event(String id, String users) {
        return "{\"version\":1,\"event_id\":\"" + id + "\",\"type\":\"group_changed\",\"user_ids\":" + users
                + ",\"group_id\":7,\"restaurant_id\":2,\"slot_id\":28,\"status\":\"CONFIRMED\",\"reservation_id\":12}";
    }

    @Test
    void routesToMembersOnly() {
        var routed = new GroupEventRouter(10).route(body(event("e1", "[1,2,4]")));
        assertTrue(routed.isPresent());
        assertEquals(Set.of(1L, 2L, 4L), routed.get().userIds());
    }

    @Test
    void browserTextHasNoRecipientsOrInternalIds() {
        String text = new GroupEventRouter(10).route(body(event("e1", "[1,2]"))).orElseThrow().browserJson();
        JsonObject json = JsonParser.parseString(text).getAsJsonObject();
        assertEquals("group_changed", json.get("type").getAsString());
        assertEquals(7, json.get("groupId").getAsLong());
        assertEquals("CONFIRMED", json.get("status").getAsString());
        assertEquals(Set.of("type", "groupId", "status"), json.keySet());
        assertFalse(text.contains("user_ids"));
        assertFalse(text.contains("event_id"));
    }

    @Test
    void secondDeliveryOfTheSameEventIsDropped() {
        var router = new GroupEventRouter(10);
        assertTrue(router.route(body(event("e1", "[1]"))).isPresent());
        assertTrue(router.route(body(event("e1", "[1]"))).isEmpty());
        assertTrue(router.route(body(event("e2", "[1]"))).isPresent());
    }

    @Test
    void oldIdsAreForgottenOnceTheMemoryIsFull() {
        var router = new GroupEventRouter(2);
        router.route(body(event("a", "[1]")));
        router.route(body(event("b", "[1]")));
        router.route(body(event("c", "[1]")));
        assertTrue(router.route(body(event("a", "[1]"))).isPresent());
    }

    @Test
    void ignoresMessagesItCannotUse() {
        var router = new GroupEventRouter(10);
        for (String bad : List.of(
                "not json", "[]", "{}",
                "{\"type\":\"waitlist_changed\",\"event_id\":\"x\",\"user_ids\":[1],\"group_id\":1}",
                event("e1", "[]"),
                event("e2", "\"1\""),
                event("e3", "[\"a\",null]"),
                "{\"type\":\"group_changed\",\"user_ids\":[1],\"group_id\":7}",
                "{\"type\":\"group_changed\",\"event_id\":\"e4\",\"user_ids\":[1]}")) {
            Optional<GroupEventRouter.Routed> routed = router.route(body(bad));
            assertTrue(routed.isEmpty(), "should ignore: " + bad);
        }
    }

    @Test
    void aBadEntryInTheRecipientListDoesNotDropTheGoodOnes() {
        var routed = new GroupEventRouter(10).route(body(event("e1", "[1,\"x\",3]")));
        assertEquals(Set.of(1L, 3L), routed.orElseThrow().userIds());
    }
}
