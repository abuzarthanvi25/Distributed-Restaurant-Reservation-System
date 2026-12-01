package it.unipi.dsmt.gatherseatweb.servlet;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNotEquals;

import java.util.HashSet;
import java.util.Set;
import org.junit.jupiter.api.Test;

class GroupRefusalMessageTest {

    @Test
    void everyKnownRefusalHasItsOwnMessage() {
        Set<String> messages = new HashSet<>();
        for (String code : new String[]{"NO_TABLE", "UNKNOWN_INVITEE", "MEMBER_SLOT_CONFLICT", "SLOT_UNAVAILABLE",
                "GROUP_EXPIRED", "GROUP_CLOSED", "NOT_INVITED", "NOT_ORGANIZER", "CONFLICT"}) {
            assertNotEquals(GroupServlet.messageFor("REJECTED"), GroupServlet.messageFor(code), code);
            messages.add(GroupServlet.messageFor(code));
        }
        assertEquals(9, messages.size());
    }

    @Test
    void otherRefusalsGetTheGenericMessageAndNeverLeakInternals() {
        String generic = GroupServlet.messageFor("REJECTED");
        assertEquals(generic, GroupServlet.messageFor("UNSUPPORTED"));
        assertEquals(generic, GroupServlet.messageFor("SOMETHING_NEW"));
    }
}
