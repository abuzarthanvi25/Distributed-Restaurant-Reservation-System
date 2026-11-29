package it.unipi.dsmt.gatherseatweb.model;

import java.util.ArrayList;
import java.util.List;

/** One restaurant with its dining slots on a day and what each slot looks like for one customer and party size. */
public class RestaurantAvailability {

    /** What the booking page shows for a slot. Availability is advisory: the booking itself can still be refused. */
    public static final String OPEN = "OPEN";           // a free table fits the party
    public static final String FULL = "FULL";           // tables could fit, but all are taken
    public static final String TOO_LARGE = "TOO_LARGE"; // no table here seats that many guests
    public static final String YOURS = "YOURS";         // the customer already booked this slot here
    public static final String BUSY = "BUSY";           // the customer holds another booking at this time

    /** Decides the state of a slot. The customer's own bookings come first, because they block a new booking. */
    public static String stateOf(boolean bookedHere, boolean bookedElsewhere, int largestTable, int guests,
                                 boolean freeTableFits) {
        if (bookedHere) {
            return YOURS;
        }
        if (bookedElsewhere) {
            return BUSY;
        }
        if (guests > largestTable) {
            return TOO_LARGE;
        }
        return freeTableFits ? OPEN : FULL;
    }

    public static class Slot {
        private final long slotId;
        private final String startsAt;
        private final String endsAt;
        private final String state;

        public Slot(long slotId, String startsAt, String endsAt, String state) {
            this.slotId = slotId;
            this.startsAt = startsAt;
            this.endsAt = endsAt;
            this.state = state;
        }

        public long getSlotId() {
            return slotId;
        }

        public String getStartsAt() {
            return startsAt;
        }

        public String getEndsAt() {
            return endsAt;
        }

        public String getState() {
            return state;
        }
    }

    private final long id;
    private final String name;
    private final String city;
    private final int maxGuests;
    private final List<Slot> slots = new ArrayList<>();

    public RestaurantAvailability(long id, String name, String city, int maxGuests) {
        this.id = id;
        this.name = name;
        this.city = city;
        this.maxGuests = maxGuests;
    }

    public long getId() {
        return id;
    }

    public String getName() {
        return name;
    }

    public String getCity() {
        return city;
    }

    /** Seats at the restaurant's largest table. */
    public int getMaxGuests() {
        return maxGuests;
    }

    public List<Slot> getSlots() {
        return slots;
    }
}
