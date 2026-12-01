package it.unipi.dsmt.gatherseatweb.service;

import com.google.gson.JsonElement;
import com.google.gson.JsonObject;

import java.util.function.Supplier;

/**
 * The body of a group action on an existing group: respond, confirm or cancel. All carry the optional retry
 * token "requestId"; respond also needs "response": "accept" or "decline". The group id is in the URL and the
 * acting customer is the session's, so neither is part of the body.
 */
public record GroupAction(String token, String response) {

    /** Body of confirm and cancel: only the optional retry token. */
    public static GroupAction parse(String body, Supplier<String> freshToken)
            throws AvailabilityRequest.InvalidRequestException {
        JsonObject json = GroupRequest.parseObject(body);
        return new GroupAction(GroupRequest.token(json, freshToken), null);
    }

    /** Body of respond: the retry token and "response": "accept" | "decline". */
    public static GroupAction parseResponse(String body, Supplier<String> freshToken)
            throws AvailabilityRequest.InvalidRequestException {
        JsonObject json = GroupRequest.parseObject(body);
        JsonElement response = json.get("response");
        if (response == null || !response.isJsonPrimitive() || !response.getAsJsonPrimitive().isString()
                || !(response.getAsString().equals("accept") || response.getAsString().equals("decline"))) {
            throw new AvailabilityRequest.InvalidRequestException("Choose accept or decline.");
        }
        return new GroupAction(GroupRequest.token(json, freshToken), response.getAsString());
    }
}
