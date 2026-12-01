package it.unipi.dsmt.gatherseatweb.servlet;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNull;

import org.junit.jupiter.api.Test;

class NotificationServletTest {

    @Test
    void upToMustBeAPositiveWholeNumber() {
        assertEquals(42L, NotificationServlet.parseUpTo("{\"upTo\":42}"));
        for (String body : new String[]{"", null, "{}", "[]", "not json", "{\"upTo\":0}", "{\"upTo\":-3}",
                "{\"upTo\":1.5}", "{\"upTo\":\"7\"}", "{\"upTo\":null}", "{\"upTo\":true}"}) {
            assertNull(NotificationServlet.parseUpTo(body), String.valueOf(body));
        }
    }
}
