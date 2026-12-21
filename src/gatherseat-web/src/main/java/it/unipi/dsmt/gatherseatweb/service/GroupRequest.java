package it.unipi.dsmt.gatherseatweb.service;

import com.google.gson.JsonArray;
import com.google.gson.JsonElement;
import com.google.gson.JsonObject;
import com.google.gson.JsonParseException;
import com.google.gson.JsonParser;

import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.TreeSet;
import java.util.function.Supplier;
import java.util.regex.Pattern;

/**
 * A validated "hold a table for a group" request:
 * {"restaurantId": 1, "slotId": 28, "invitees": ["bob@example.com", ...], "requestId": "..."}.
 *
 * The invitees are other registered customers, identified by email. The organizer is not in the list (it is the
 * signed-in customer, taken from the session) and counts as one guest, so the party is invitees + 1 and never
 * more than {@link AvailabilityRequest#MAX_GUESTS}. Emails are trimmed, lower-cased and sorted, so the same
 * invitation always produces the same command. requestId is the client's retry token, as for bookings.
 */
public record GroupRequest(long restaurantId, long slotId, List<String> invitees, String token, Long tableId) {

    /** Most people that can be invited: the organizer takes one of the seats. */
    public static final int MAX_INVITEES = AvailabilityRequest.MAX_GUESTS - 1;

    private static final Pattern TOKEN = Pattern.compile("^[A-Za-z0-9-]{8,38}$");
    /** Deliberately loose: the database decides whether an address belongs to a customer. */
    private static final Pattern EMAIL = Pattern.compile("^[^\\s@]+@[^\\s@]+\\.[^\\s@]+$");

    public static GroupRequest parse(String body, Supplier<String> freshToken)
            throws AvailabilityRequest.InvalidRequestException {
        JsonObject json = parseObject(body);

        long restaurantId = positiveWholeNumber(json, "restaurantId", "Choose a restaurant.");
        long slotId = positiveWholeNumber(json, "slotId", "Choose a time.");

        JsonElement list = json.get("invitees");
        if (list == null || !list.isJsonArray() || list.getAsJsonArray().isEmpty()) {
            throw new AvailabilityRequest.InvalidRequestException("Invite at least one person by email.");
        }
        JsonArray array = list.getAsJsonArray();
        if (array.size() > MAX_INVITEES) {
            throw new AvailabilityRequest.InvalidRequestException(
                    "You can invite up to " + MAX_INVITEES + " people.");
        }
        TreeSet<String> emails = new TreeSet<>();
        for (JsonElement item : array) {
            if (!item.isJsonPrimitive() || !item.getAsJsonPrimitive().isString()) {
                throw new AvailabilityRequest.InvalidRequestException("Every invitee must be an email address.");
            }
            String email = item.getAsString().trim().toLowerCase(Locale.ROOT);
            if (email.length() > 255 || !EMAIL.matcher(email).matches()) {
                throw new AvailabilityRequest.InvalidRequestException(
                        "\"" + item.getAsString().trim() + "\" is not a valid email address.");
            }
            if (!emails.add(email)) {
                throw new AvailabilityRequest.InvalidRequestException(
                        "Each person can only be invited once: " + email + ".");
            }
        }
        return new GroupRequest(restaurantId, slotId, new ArrayList<>(emails), token(json, freshToken),
                BookingRequest.optionalTable(json));
    }

    /** The party size: everyone invited plus the organizer. */
    public int guests() {
        return invitees.size() + 1;
    }

    /** The "requestId" retry token of a body, or a fresh one when it is missing. Shared with {@link GroupAction}. */
    static String token(JsonObject json, Supplier<String> freshToken)
            throws AvailabilityRequest.InvalidRequestException {
        JsonElement given = json.get("requestId");
        if (given == null || given.isJsonNull()) {
            return freshToken.get();
        }
        if (given.isJsonPrimitive() && given.getAsJsonPrimitive().isString()
                && TOKEN.matcher(given.getAsString()).matches()) {
            return given.getAsString();
        }
        throw new AvailabilityRequest.InvalidRequestException("The request id is not valid.");
    }

    /** A body that is a JSON object; an empty body is an empty object. */
    static JsonObject parseObject(String body) throws AvailabilityRequest.InvalidRequestException {
        try {
            JsonElement parsed = JsonParser.parseString(body == null || body.isBlank() ? "{}" : body);
            if (!parsed.isJsonObject()) {
                throw new AvailabilityRequest.InvalidRequestException("Send the request as a JSON object.");
            }
            return parsed.getAsJsonObject();
        } catch (JsonParseException e) {
            throw new AvailabilityRequest.InvalidRequestException("Send the request as a JSON object.");
        }
    }

    private static long positiveWholeNumber(JsonObject json, String field, String message)
            throws AvailabilityRequest.InvalidRequestException {
        JsonElement element = json.get(field);
        if (element == null || !element.isJsonPrimitive() || !element.getAsJsonPrimitive().isNumber()) {
            throw new AvailabilityRequest.InvalidRequestException(message);
        }
        try {
            long value = element.getAsBigDecimal().longValueExact();
            if (value >= 1) {
                return value;
            }
        } catch (ArithmeticException | NumberFormatException ignored) {
            // falls through to the message below
        }
        throw new AvailabilityRequest.InvalidRequestException(message);
    }
}
