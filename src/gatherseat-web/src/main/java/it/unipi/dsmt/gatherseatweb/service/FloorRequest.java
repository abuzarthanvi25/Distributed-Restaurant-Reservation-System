package it.unipi.dsmt.gatherseatweb.service;

/** Validated parameters of a floor plan request: which restaurant, which slot, for how many guests. */
public record FloorRequest(long restaurantId, long slotId, int guests) {

    public static FloorRequest parse(String restaurantId, String slotId, String guests)
            throws AvailabilityRequest.InvalidRequestException {
        return new FloorRequest(
                id(restaurantId, "restaurantId"), id(slotId, "slotId"), AvailabilityRequest.parseGuests(guests));
    }

    private static long id(String value, String name) throws AvailabilityRequest.InvalidRequestException {
        if (value != null && !value.isBlank()) {
            try {
                long parsed = Long.parseLong(value.trim());
                if (parsed > 0) {
                    return parsed;
                }
            } catch (NumberFormatException ignored) {
                // falls through to the message below
            }
        }
        throw new AvailabilityRequest.InvalidRequestException("Missing or invalid " + name + ".");
    }
}
