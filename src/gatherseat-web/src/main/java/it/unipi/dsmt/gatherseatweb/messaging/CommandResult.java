package it.unipi.dsmt.gatherseatweb.messaging;

/**
 * Outcome of sending a command through RabbitMQ and waiting for the worker's reply.
 *
 * SUCCESS      the worker confirmed the command (code CONFIRMED, CANCELLED or ALREADY_CANCELLED).
 * REJECTED     the worker refused it. The code says why: NO_TABLE, MEMBER_SLOT_CONFLICT, SLOT_UNAVAILABLE,
 *              CONFLICT, REJECTED (bad input) or UNSUPPORTED.
 * UNKNOWN      the command was (or may have been) delivered but no valid reply arrived in time.
 *              The effect may or may not have happened, so the caller must not claim either.
 * UNAVAILABLE  the command was certainly not delivered (broker down or no queue to receive it).
 *
 * reservationId is set when the worker's reply carried one (a confirmed booking or a cancellation).
 */
public record CommandResult(Kind kind, String code, String message, Long reservationId) {

    public enum Kind { SUCCESS, REJECTED, UNKNOWN, UNAVAILABLE }

    public static CommandResult success(String code, Long reservationId) {
        return new CommandResult(Kind.SUCCESS, code, null, reservationId);
    }

    public static CommandResult rejected(String code, String message) {
        return new CommandResult(Kind.REJECTED, code, message, null);
    }

    public static CommandResult unknown(String message) {
        return new CommandResult(Kind.UNKNOWN, null, message, null);
    }

    public static CommandResult unavailable(String message) {
        return new CommandResult(Kind.UNAVAILABLE, null, message, null);
    }
}
