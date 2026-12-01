package it.unipi.dsmt.gatherseatweb.messaging;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNull;

import org.junit.jupiter.api.Test;

class CommandPublisherReplyTest {

    @Test
    void confirmedBookingCarriesTheReservationId() {
        CommandResult result = CommandPublisher.parseReply(
                "{\"request_id\":\"r\",\"code\":\"CONFIRMED\",\"reservation_id\":42,\"table_id\":3}");
        assertEquals(CommandResult.Kind.SUCCESS, result.kind());
        assertEquals("CONFIRMED", result.code());
        assertEquals(42L, result.reservationId());
    }

    @Test
    void cancellationsAreSuccesses() {
        for (String code : new String[]{"CANCELLED", "ALREADY_CANCELLED"}) {
            CommandResult result = CommandPublisher.parseReply(
                    "{\"request_id\":\"r\",\"code\":\"" + code + "\",\"reservation_id\":7}");
            assertEquals(CommandResult.Kind.SUCCESS, result.kind(), code);
            assertEquals(7L, result.reservationId());
        }
    }

    @Test
    void groupCommandsAreSuccessesAndKeepTheirReply() {
        for (String code : new String[]{"GROUP_CREATED", "RESPONDED", "GROUP_CONFIRMED", "GROUP_CANCELLED"}) {
            CommandResult result = CommandPublisher.parseReply(
                    "{\"request_id\":\"r\",\"code\":\"" + code + "\",\"group_id\":9,\"reservation_id\":31,"
                            + "\"guests\":3,\"deadline_at\":\"2030-01-01T12:00:00\"}");
            assertEquals(CommandResult.Kind.SUCCESS, result.kind(), code);
            assertEquals(code, result.code());
            assertEquals(9L, result.replyLong("group_id"));
            assertEquals(31L, result.reservationId());
            assertEquals(3L, result.replyLong("guests"));
            assertEquals("2030-01-01T12:00:00", result.replyString("deadline_at"));
            assertNull(result.replyLong("missing"));
        }
    }

    @Test
    void groupRefusalsKeepTheirCode() {
        for (String code : new String[]{"UNKNOWN_INVITEE", "NOT_INVITED", "NOT_ORGANIZER", "GROUP_CLOSED",
                "GROUP_EXPIRED"}) {
            CommandResult result = CommandPublisher.parseReply("{\"request_id\":\"r\",\"code\":\"" + code + "\"}");
            assertEquals(CommandResult.Kind.REJECTED, result.kind(), code);
            assertEquals(code, result.code());
        }
    }

    @Test
    void refusalsKeepTheirCode() {
        for (String code : new String[]{"NO_TABLE", "MEMBER_SLOT_CONFLICT", "SLOT_UNAVAILABLE", "CONFLICT",
                "REJECTED", "UNSUPPORTED"}) {
            CommandResult result = CommandPublisher.parseReply("{\"request_id\":\"r\",\"code\":\"" + code + "\"}");
            assertEquals(CommandResult.Kind.REJECTED, result.kind(), code);
            assertEquals(code, result.code());
            assertNull(result.reservationId());
        }
    }

    @Test
    void theWorkersMessageIsKept() {
        CommandResult result = CommandPublisher.parseReply(
                "{\"request_id\":\"r\",\"code\":\"REJECTED\",\"message\":\"Request ID reused\"}");
        assertEquals("Request ID reused", result.message());
    }

    @Test
    void unreadableRepliesProveNothing() {
        for (String reply : new String[]{"", "not json", "[]", "{}", "{\"code\":null}"}) {
            assertEquals(CommandResult.Kind.UNKNOWN, CommandPublisher.parseReply(reply).kind(), reply);
        }
    }
}
