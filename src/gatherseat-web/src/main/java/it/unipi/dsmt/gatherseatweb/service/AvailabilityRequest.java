package it.unipi.dsmt.gatherseatweb.service;

import java.time.DateTimeException;
import java.time.LocalDate;
import java.util.function.Supplier;

/** Validated parameters of an availability search. */
public record AvailabilityRequest(LocalDate date, int guests) {

    public static final int DEFAULT_GUESTS = 2;
    public static final int MAX_GUESTS = 20;
    private static final int MAX_DAYS_AHEAD = 365;

    /** Thrown with a message that is safe to show to the user. */
    public static class InvalidRequestException extends Exception {
        public InvalidRequestException(String message) {
            super(message);
        }
    }

    /**
     * Parses the query parameters. A missing date means "the first day with an upcoming slot"
     * (looked up lazily through {@code defaultDate}); missing guests means {@value #DEFAULT_GUESTS}.
     */
    public static AvailabilityRequest parse(String date, String guests, LocalDate today,
                                            Supplier<LocalDate> defaultDate) throws InvalidRequestException {
        int partySize = parseGuests(guests);

        LocalDate day;
        if (date == null || date.isBlank()) {
            day = defaultDate.get();
        } else {
            try {
                day = LocalDate.parse(date.trim());
            } catch (DateTimeException e) {
                throw new InvalidRequestException("Enter the date as YYYY-MM-DD.");
            }
        }
        if (day.isBefore(today) || day.isAfter(today.plusDays(MAX_DAYS_AHEAD))) {
            throw new InvalidRequestException("Choose a date from today up to a year ahead.");
        }
        return new AvailabilityRequest(day, partySize);
    }

    /** Guests as a whole number from 1 to {@value #MAX_GUESTS}. Shared with booking requests. */
    public static int parseGuests(String guests) throws InvalidRequestException {
        if (guests == null || guests.isBlank()) {
            return DEFAULT_GUESTS;
        }
        try {
            int value = Integer.parseInt(guests.trim());
            if (value >= 1 && value <= MAX_GUESTS) {
                return value;
            }
        } catch (NumberFormatException ignored) {
            // falls through to the message below
        }
        throw new InvalidRequestException("Guests must be a whole number from 1 to " + MAX_GUESTS + ".");
    }
}
