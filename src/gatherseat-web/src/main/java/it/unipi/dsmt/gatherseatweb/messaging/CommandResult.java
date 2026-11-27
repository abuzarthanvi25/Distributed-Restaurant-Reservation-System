package it.unipi.dsmt.gatherseatweb.messaging;

/**
 * Outcome of sending a command through RabbitMQ and waiting for the worker's reply.
 *
 * SUCCESS      the worker confirmed the command (code CANCELLED or ALREADY_CANCELLED).
 * REJECTED     the worker refused it (business rule, bad input, unsupported operation).
 * UNKNOWN      the command was (or may have been) delivered but no valid reply arrived in time.
 *              The effect may or may not have happened, so the caller must not claim either.
 * UNAVAILABLE  the command was certainly not delivered (broker down or no queue to receive it).
 */
public record CommandResult(Kind kind, String code, String message) {

    public enum Kind { SUCCESS, REJECTED, UNKNOWN, UNAVAILABLE }

    public static CommandResult success(String code) {
        return new CommandResult(Kind.SUCCESS, code, null);
    }

    public static CommandResult rejected(String code, String message) {
        return new CommandResult(Kind.REJECTED, code, message);
    }

    public static CommandResult unknown(String message) {
        return new CommandResult(Kind.UNKNOWN, null, message);
    }

    public static CommandResult unavailable(String message) {
        return new CommandResult(Kind.UNAVAILABLE, null, message);
    }
}
