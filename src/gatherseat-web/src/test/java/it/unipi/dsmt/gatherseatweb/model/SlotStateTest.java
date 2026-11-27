package it.unipi.dsmt.gatherseatweb.model;

import static it.unipi.dsmt.gatherseatweb.model.RestaurantAvailability.BUSY;
import static it.unipi.dsmt.gatherseatweb.model.RestaurantAvailability.FULL;
import static it.unipi.dsmt.gatherseatweb.model.RestaurantAvailability.OPEN;
import static it.unipi.dsmt.gatherseatweb.model.RestaurantAvailability.TOO_LARGE;
import static it.unipi.dsmt.gatherseatweb.model.RestaurantAvailability.YOURS;
import static it.unipi.dsmt.gatherseatweb.model.RestaurantAvailability.stateOf;
import static org.junit.jupiter.api.Assertions.assertEquals;

import org.junit.jupiter.api.Test;

class SlotStateTest {

    @Test
    void freeTableThatFitsIsOpen() {
        assertEquals(OPEN, stateOf(false, false, 6, 4, true));
    }

    @Test
    void noFreeTableMeansFull() {
        assertEquals(FULL, stateOf(false, false, 6, 4, false));
    }

    @Test
    void partyLargerThanEveryTableIsTooLarge() {
        assertEquals(TOO_LARGE, stateOf(false, false, 4, 5, false));
    }

    @Test
    void theCustomersOwnBookingsComeFirst() {
        assertEquals(YOURS, stateOf(true, true, 4, 9, false));
        assertEquals(BUSY, stateOf(false, true, 4, 2, true));
    }
}
