package it.unipi.dsmt.gatherseatweb.service;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertThrows;

import org.junit.jupiter.api.Test;

class GroupActionTest {

    @Test
    void confirmAndCancelNeedNoBody() throws Exception {
        for (String body : new String[]{"", "{}", null}) {
            GroupAction action = GroupAction.parse(body, () -> "generated-token-1");
            assertEquals("generated-token-1", action.token());
            assertNull(action.response());
        }
    }

    @Test
    void clientTokenIsKeptSoARetryRepeatsTheSameRequest() throws Exception {
        assertEquals("abcd1234-ef56",
                GroupAction.parse("{\"requestId\":\"abcd1234-ef56\"}", () -> "generated-token-1").token());
    }

    @Test
    void invalidTokenIsRefused() {
        assertThrows(AvailabilityRequest.InvalidRequestException.class,
                () -> GroupAction.parse("{\"requestId\":\"x\"}", () -> "generated-token-1"));
    }

    @Test
    void respondNeedsAcceptOrDecline() throws Exception {
        assertEquals("accept", GroupAction.parseResponse("{\"response\":\"accept\"}", () -> "generated-token-1").response());
        assertEquals("decline", GroupAction.parseResponse("{\"response\":\"decline\"}", () -> "generated-token-1").response());
        for (String body : new String[]{"{}", "{\"response\":\"maybe\"}", "{\"response\":\"ACCEPT\"}",
                "{\"response\":true}", ""}) {
            assertThrows(AvailabilityRequest.InvalidRequestException.class,
                    () -> GroupAction.parseResponse(body, () -> "generated-token-1"), body);
        }
    }
}
