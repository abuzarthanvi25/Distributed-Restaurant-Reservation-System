package it.unipi.dsmt.gatherseatweb.service;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;

import java.util.List;
import org.junit.jupiter.api.Test;

class GroupRequestTest {

    private GroupRequest parse(String body) throws Exception {
        return GroupRequest.parse(body, () -> "generated-token-1");
    }

    @Test
    void validRequestIsAccepted() throws Exception {
        GroupRequest request = parse("{\"restaurantId\":1,\"slotId\":28,"
                + "\"invitees\":[\"bob@example.com\",\"carol@example.com\"],\"requestId\":\"abcd1234-ef56\"}");
        assertEquals(1L, request.restaurantId());
        assertEquals(28L, request.slotId());
        assertEquals(List.of("bob@example.com", "carol@example.com"), request.invitees());
        assertEquals("abcd1234-ef56", request.token());
    }

    @Test
    void thePartyIsTheInviteesPlusTheOrganizer() throws Exception {
        assertEquals(3, parse("{\"restaurantId\":1,\"slotId\":2,\"invitees\":[\"a@x.io\",\"b@x.io\"]}").guests());
    }

    @Test
    void emailsAreTrimmedLowerCasedAndSortedSoTheSameInvitationIsTheSameCommand() throws Exception {
        GroupRequest request = parse("{\"restaurantId\":1,\"slotId\":2,\"invitees\":[\" Zed@X.io \",\"amy@x.io\"]}");
        assertEquals(List.of("amy@x.io", "zed@x.io"), request.invitees());
    }

    @Test
    void missingTokenGetsAFreshOne() throws Exception {
        assertEquals("generated-token-1", parse("{\"restaurantId\":1,\"slotId\":2,\"invitees\":[\"a@x.io\"]}").token());
    }

    @Test
    void invalidTokenIsRefused() {
        assertThrows(AvailabilityRequest.InvalidRequestException.class, () -> parse(
                "{\"restaurantId\":1,\"slotId\":2,\"invitees\":[\"a@x.io\"],\"requestId\":\"no spaces allowed\"}"));
    }

    @Test
    void restaurantAndSlotMustBePositiveWholeNumbers() {
        for (String body : new String[]{
                "{\"slotId\":2,\"invitees\":[\"a@x.io\"]}",
                "{\"restaurantId\":0,\"slotId\":2,\"invitees\":[\"a@x.io\"]}",
                "{\"restaurantId\":\"1\",\"slotId\":2,\"invitees\":[\"a@x.io\"]}",
                "{\"restaurantId\":1.5,\"slotId\":2,\"invitees\":[\"a@x.io\"]}",
                "{\"restaurantId\":1,\"invitees\":[\"a@x.io\"]}",
                "{\"restaurantId\":1,\"slotId\":-4,\"invitees\":[\"a@x.io\"]}"}) {
            assertThrows(AvailabilityRequest.InvalidRequestException.class, () -> parse(body), body);
        }
    }

    @Test
    void inviteesAreRequiredAndMustBeEmails() {
        for (String invitees : new String[]{"", ",\"invitees\":[]", ",\"invitees\":\"a@x.io\"",
                ",\"invitees\":[42]", ",\"invitees\":[\"not-an-email\"]", ",\"invitees\":[\"a b@x.io\"]",
                ",\"invitees\":[null]"}) {
            String body = "{\"restaurantId\":1,\"slotId\":2" + invitees + "}";
            assertThrows(AvailabilityRequest.InvalidRequestException.class, () -> parse(body), body);
        }
    }

    @Test
    void thesamePersonCannotBeInvitedTwiceEvenWithDifferentCase() {
        assertThrows(AvailabilityRequest.InvalidRequestException.class, () -> parse(
                "{\"restaurantId\":1,\"slotId\":2,\"invitees\":[\"a@x.io\",\" A@X.IO\"]}"));
    }

    @Test
    void thePartyCannotExceedTheGuestLimit() throws Exception {
        StringBuilder ok = new StringBuilder();
        StringBuilder tooMany = new StringBuilder();
        for (int i = 0; i < GroupRequest.MAX_INVITEES + 1; i++) {
            if (i < GroupRequest.MAX_INVITEES) {
                ok.append(i > 0 ? "," : "").append("\"p").append(i).append("@x.io\"");
            }
            tooMany.append(i > 0 ? "," : "").append("\"p").append(i).append("@x.io\"");
        }
        assertEquals(AvailabilityRequest.MAX_GUESTS,
                parse("{\"restaurantId\":1,\"slotId\":2,\"invitees\":[" + ok + "]}").guests());
        assertThrows(AvailabilityRequest.InvalidRequestException.class,
                () -> parse("{\"restaurantId\":1,\"slotId\":2,\"invitees\":[" + tooMany + "]}"));
    }

    @Test
    void bodyMustBeAJsonObject() {
        for (String body : new String[]{"", "[]", "not json", "42"}) {
            assertThrows(AvailabilityRequest.InvalidRequestException.class, () -> parse(body), body);
        }
    }
}
