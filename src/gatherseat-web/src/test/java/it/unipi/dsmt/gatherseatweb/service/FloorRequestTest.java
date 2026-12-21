package it.unipi.dsmt.gatherseatweb.service;

import org.junit.jupiter.api.Test;

import static org.junit.jupiter.api.Assertions.*;

class FloorRequestTest {

    @Test
    void parsesIdsAndGuests() throws Exception {
        FloorRequest r = FloorRequest.parse(" 2 ", "57", "4");
        assertEquals(2L, r.restaurantId());
        assertEquals(57L, r.slotId());
        assertEquals(4, r.guests());
    }

    @Test
    void guestsDefaultToTwo() throws Exception {
        assertEquals(AvailabilityRequest.DEFAULT_GUESTS, FloorRequest.parse("1", "1", null).guests());
    }

    @Test
    void rejectsMissingBadOrNonPositiveIds() {
        for (String[] bad : new String[][]{{null, "1"}, {"", "1"}, {"x", "1"}, {"0", "1"}, {"-3", "1"}, {"1", null}, {"1", "1.5"}}) {
            assertThrows(AvailabilityRequest.InvalidRequestException.class,
                    () -> FloorRequest.parse(bad[0], bad[1], "2"), String.join("|", String.valueOf(bad[0]), String.valueOf(bad[1])));
        }
    }

    @Test
    void rejectsPartiesOutsideOneToTwenty() {
        assertThrows(AvailabilityRequest.InvalidRequestException.class, () -> FloorRequest.parse("1", "1", "0"));
        assertThrows(AvailabilityRequest.InvalidRequestException.class, () -> FloorRequest.parse("1", "1", "21"));
    }
}
