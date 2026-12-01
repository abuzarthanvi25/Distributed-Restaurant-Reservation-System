package it.unipi.dsmt.gatherseatweb.messaging;

import com.google.gson.JsonObject;

/**
 * Outcome of sending a command through RabbitMQ and waiting for the worker's reply.
 *
 * SUCCESS      the worker confirmed the command (code CONFIRMED, CANCELLED or ALREADY_CANCELLED, or for group
 *              commands GROUP_CREATED, RESPONDED, GROUP_CONFIRMED or GROUP_CANCELLED).
 * REJECTED     the worker refused it. The code says why: NO_TABLE, MEMBER_SLOT_CONFLICT, SLOT_UNAVAILABLE,
 *              CONFLICT, REJECTED (bad input) or UNSUPPORTED, and for groups also UNKNOWN_INVITEE, NOT_INVITED,
 *              NOT_ORGANIZER, GROUP_CLOSED or GROUP_EXPIRED.
 * UNKNOWN      the command was (or may have been) delivered but no valid reply arrived in time.
 *              The effect may or may not have happened, so the caller must not claim either.
 * UNAVAILABLE  the command was certainly not delivered (broker down or no queue to receive it).
 *
 * reservationId is set when the worker's reply carried one (a confirmed booking or a cancellation).
 * reply is the worker's whole reply on SUCCESS (group_id, deadline_at, guests, ...), null otherwise.
 */
public record CommandResult(Kind kind, String code, String message, Long reservationId, JsonObject reply) {

    public enum Kind { SUCCESS, REJECTED, UNKNOWN, UNAVAILABLE }

    public static CommandResult success(String code, Long reservationId) {
        return new CommandResult(Kind.SUCCESS, code, null, reservationId, null);
    }

    public static CommandResult success(String code, Long reservationId, JsonObject reply) {
        return new CommandResult(Kind.SUCCESS, code, null, reservationId, reply);
    }

    public static CommandResult rejected(String code, String message) {
        return new CommandResult(Kind.REJECTED, code, message, null, null);
    }

    public static CommandResult unknown(String message) {
        return new CommandResult(Kind.UNKNOWN, null, message, null, null);
    }

    public static CommandResult unavailable(String message) {
        return new CommandResult(Kind.UNAVAILABLE, null, message, null, null);
    }

    /** A number field of the reply, or null when it is missing. */
    public Long replyLong(String field) {
        return reply != null && reply.has(field) && !reply.get(field).isJsonNull()
                ? reply.get(field).getAsLong() : null;
    }

    /** A text field of the reply, or null when it is missing. */
    public String replyString(String field) {
        return reply != null && reply.has(field) && !reply.get(field).isJsonNull()
                ? reply.get(field).getAsString() : null;
    }
}
