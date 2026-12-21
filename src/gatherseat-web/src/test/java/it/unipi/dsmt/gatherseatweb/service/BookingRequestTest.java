package it.unipi.dsmt.gatherseatweb.service;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;

import org.junit.jupiter.api.Test;

class BookingRequestTest {

    private BookingRequest parse(String body) throws Exception {
        return BookingRequest.parse(body, () -> "generated-token-1");
    }

    @Test
    void validRequestIsAccepted() throws Exception {
        BookingRequest request = parse("{\"restaurantId\":1,\"slotId\":28,\"guests\":2,\"requestId\":\"abcd1234-ef56\"}");
        assertEquals(1L, request.restaurantId());
        assertEquals(28L, request.slotId());
        assertEquals(2, request.guests());
        assertEquals("abcd1234-ef56", request.token());
    }

    @Test
    void missingTokenGetsAFreshOne() throws Exception {
        assertEquals("generated-token-1", parse("{\"restaurantId\":1,\"slotId\":2,\"guests\":3}").token());
        assertEquals("generated-token-1",
                parse("{\"restaurantId\":1,\"slotId\":2,\"guests\":3,\"requestId\":null}").token());
    }

    @Test
    void aUuidIsAValidToken() throws Exception {
        String uuid = java.util.UUID.randomUUID().toString();
        assertEquals(uuid, parse("{\"restaurantId\":1,\"slotId\":2,\"guests\":3,\"requestId\":\"" + uuid + "\"}").token());
    }

    @Test
    void badTokensAreRefused() {
        for (String token : new String[]{"short", "has space in it", "a".repeat(39), "semi;colon-12345", "12345678\\n"}) {
            assertThrows(AvailabilityRequest.InvalidRequestException.class,
                    () -> parse("{\"restaurantId\":1,\"slotId\":2,\"guests\":3,\"requestId\":\"" + token + "\"}"), token);
        }
        assertThrows(AvailabilityRequest.InvalidRequestException.class,
                () -> parse("{\"restaurantId\":1,\"slotId\":2,\"guests\":3,\"requestId\":12345678}"));
    }

    @Test
    void badNumbersAreRefused() {
        String[] bodies = {
                "{\"slotId\":2,\"guests\":3}",                                    // missing restaurant
                "{\"restaurantId\":1,\"guests\":3}",                              // missing slot
                "{\"restaurantId\":1,\"slotId\":2}",                              // missing guests
                "{\"restaurantId\":0,\"slotId\":2,\"guests\":3}",
                "{\"restaurantId\":1,\"slotId\":-2,\"guests\":3}",
                "{\"restaurantId\":1,\"slotId\":2,\"guests\":0}",
                "{\"restaurantId\":1,\"slotId\":2,\"guests\":21}",
                "{\"restaurantId\":1,\"slotId\":2,\"guests\":2.5}",
                "{\"restaurantId\":\"1\",\"slotId\":2,\"guests\":3}",             // strings are not numbers
                "{\"restaurantId\":1,\"slotId\":2,\"guests\":null}",
                "{\"restaurantId\":1e30,\"slotId\":2,\"guests\":3}",
        };
        for (String body : bodies) {
            assertThrows(AvailabilityRequest.InvalidRequestException.class, () -> parse(body), body);
        }
    }

    @Test
    void notAJsonObjectIsRefused() {
        for (String body : new String[]{"", "   ", "[1,2]", "\"text\"", "42", "{not json", null}) {
            assertThrows(AvailabilityRequest.InvalidRequestException.class, () -> parse(body), String.valueOf(body));
        }
    }

    @Test
    void aCustomerIdInTheBodyIsIgnored() throws Exception {
        BookingRequest request = parse("{\"restaurantId\":1,\"slotId\":2,\"guests\":3,\"actor_id\":99,\"customerId\":99}");
        assertEquals(3, request.guests()); // the record has no customer id at all
    }

    @Test
    void tableIdIsOptional() throws Exception {
        assertEquals(null, parse("{\"restaurantId\":1,\"slotId\":2,\"guests\":3}").tableId());
        assertEquals(null, parse("{\"restaurantId\":1,\"slotId\":2,\"guests\":3,\"tableId\":null}").tableId());
        assertEquals(14L, parse("{\"restaurantId\":1,\"slotId\":2,\"guests\":3,\"tableId\":14}").tableId());
    }

    @Test
    void badTableIdsAreRefused() {
        for (String table : new String[]{"0", "-3", "1.5", "\"4\"", "true", "[4]"}) {
            assertThrows(AvailabilityRequest.InvalidRequestException.class,
                    () -> parse("{\"restaurantId\":1,\"slotId\":2,\"guests\":3,\"tableId\":" + table + "}"), table);
        }
    }
}
