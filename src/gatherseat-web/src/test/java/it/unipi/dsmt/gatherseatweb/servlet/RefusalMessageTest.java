package it.unipi.dsmt.gatherseatweb.servlet;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNotEquals;

import org.junit.jupiter.api.Test;

class RefusalMessageTest {

    @Test
    void everyKnownRefusalHasItsOwnMessage() {
        assertEquals("No table is free for that many guests at this time.", CreateBookingServlet.messageFor("NO_TABLE"));
        assertEquals("You already have a booking at this time.", CreateBookingServlet.messageFor("MEMBER_SLOT_CONFLICT"));
        assertEquals("That time is not available at this restaurant.", CreateBookingServlet.messageFor("SLOT_UNAVAILABLE"));
        assertEquals("Someone just took that table. Please try again.", CreateBookingServlet.messageFor("CONFLICT"));
    }

    @Test
    void otherRefusalsGetTheGenericMessageAndNeverLeakInternals() {
        String generic = CreateBookingServlet.messageFor("REJECTED");
        assertEquals(generic, CreateBookingServlet.messageFor("UNSUPPORTED"));
        assertEquals(generic, CreateBookingServlet.messageFor("SOMETHING_NEW"));
        assertNotEquals(CreateBookingServlet.messageFor("NO_TABLE"), generic);
    }
}
