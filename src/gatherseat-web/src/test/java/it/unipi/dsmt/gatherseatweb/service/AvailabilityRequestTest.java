package it.unipi.dsmt.gatherseatweb.service;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;

import java.time.LocalDate;
import org.junit.jupiter.api.Test;

class AvailabilityRequestTest {

    private static final LocalDate TODAY = LocalDate.of(2026, 11, 27);
    private static final LocalDate FIRST_SLOT_DAY = LocalDate.of(2026, 11, 28);

    private AvailabilityRequest parse(String date, String guests) throws Exception {
        return AvailabilityRequest.parse(date, guests, TODAY, () -> FIRST_SLOT_DAY);
    }

    @Test
    void missingParametersUseTheDefaults() throws Exception {
        AvailabilityRequest request = parse(null, null);
        assertEquals(FIRST_SLOT_DAY, request.date());
        assertEquals(2, request.guests());
        assertEquals(FIRST_SLOT_DAY, parse("  ", "").date());
    }

    @Test
    void validValuesAreAccepted() throws Exception {
        AvailabilityRequest request = parse("2026-12-01", " 6 ");
        assertEquals(LocalDate.of(2026, 12, 1), request.date());
        assertEquals(6, request.guests());
        assertEquals(TODAY, parse("2026-11-27", "1").date());
        assertEquals(20, parse("2026-11-27", "20").guests());
    }

    @Test
    void badGuestsAreRejected() {
        for (String guests : new String[]{"0", "-1", "21", "two", "2.5"}) {
            assertThrows(AvailabilityRequest.InvalidRequestException.class, () -> parse("2026-12-01", guests), guests);
        }
    }

    @Test
    void badDatesAreRejected() {
        for (String date : new String[]{"tomorrow", "2026-13-01", "01/12/2026", "2026-11-26", "2028-01-01"}) {
            assertThrows(AvailabilityRequest.InvalidRequestException.class, () -> parse(date, "2"), date);
        }
    }
}
