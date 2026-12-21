package it.unipi.dsmt.gatherseatweb.service;

import com.google.gson.JsonElement;
import com.google.gson.JsonObject;
import com.google.gson.JsonParseException;
import com.google.gson.JsonParser;

import java.util.regex.Pattern;

/**
 * A validated "book a table" request: {"restaurantId": 1, "slotId": 28, "guests": 2, "tableId": 4, "requestId": "..."}.
 * tableId is optional: the table the customer picked on the floor plan. Without it the worker gives the smallest
 * free table that fits, as it always did.
 * requestId is the client's retry token: sending the same token again repeats the same request, which the
 * database answers with the stored result, so a booking is never made twice. It is optional (a fresh token is
 * made when it is missing). The customer id is never part of the request; it comes from the session.
 */
public record BookingRequest(long restaurantId, long slotId, int guests, String token, Long tableId) {

    /** 8 to 38 characters keeps "book-<customer id>-<token>" within 64 characters, the limit other components use. */
    private static final Pattern TOKEN = Pattern.compile("^[A-Za-z0-9-]{8,38}$");

    /** Parses a JSON body. {@code freshToken} supplies a token when the client sent none. */
    public static BookingRequest parse(String body, java.util.function.Supplier<String> freshToken)
            throws AvailabilityRequest.InvalidRequestException {
        JsonObject json;
        try {
            JsonElement parsed = JsonParser.parseString(body == null ? "" : body);
            if (!parsed.isJsonObject()) {
                throw new AvailabilityRequest.InvalidRequestException("Send the booking as a JSON object.");
            }
            json = parsed.getAsJsonObject();
        } catch (JsonParseException e) {
            throw new AvailabilityRequest.InvalidRequestException("Send the booking as a JSON object.");
        }

        long restaurantId = positiveWholeNumber(json, "restaurantId", Long.MAX_VALUE, "Choose a restaurant.");
        long slotId = positiveWholeNumber(json, "slotId", Long.MAX_VALUE, "Choose a time.");
        int guests = (int) positiveWholeNumber(json, "guests", AvailabilityRequest.MAX_GUESTS,
                "Guests must be a whole number from 1 to " + AvailabilityRequest.MAX_GUESTS + ".");

        String token;
        JsonElement given = json.get("requestId");
        if (given == null || given.isJsonNull()) {
            token = freshToken.get();
        } else if (given.isJsonPrimitive() && given.getAsJsonPrimitive().isString()
                && TOKEN.matcher(given.getAsString()).matches()) {
            token = given.getAsString();
        } else {
            throw new AvailabilityRequest.InvalidRequestException("The request id is not valid.");
        }
        return new BookingRequest(restaurantId, slotId, guests, token, optionalTable(json));
    }

    /** The "tableId" field: null when absent or null, else a positive whole number. Shared with group requests. */
    public static Long optionalTable(JsonObject json) throws AvailabilityRequest.InvalidRequestException {
        JsonElement element = json.get("tableId");
        if (element == null || element.isJsonNull()) {
            return null;
        }
        return positiveWholeNumber(json, "tableId", Long.MAX_VALUE, "Choose a table from the map.");
    }

    /** A JSON number without a fraction, from 1 to max. Strings and other types are refused. */
    private static long positiveWholeNumber(JsonObject json, String field, long max, String message)
            throws AvailabilityRequest.InvalidRequestException {
        JsonElement element = json.get(field);
        if (element == null || !element.isJsonPrimitive() || !element.getAsJsonPrimitive().isNumber()) {
            throw new AvailabilityRequest.InvalidRequestException(message);
        }
        try {
            long value = element.getAsBigDecimal().longValueExact();
            if (value >= 1 && value <= max) {
                return value;
            }
        } catch (ArithmeticException | NumberFormatException ignored) {
            // falls through to the message below
        }
        throw new AvailabilityRequest.InvalidRequestException(message);
    }
}
