package it.unipi.dsmt.gatherseatweb.model;

import java.util.List;

/**
 * A group booking as one of its members sees it. Times are local, ISO-8601 strings.
 *
 * status is what the customer should read: PENDING (table held, members responding), CONFIRMED, CANCELLED or
 * EXPIRED. A hold whose deadline has passed reads EXPIRED even before the worker's sweeper has released the table.
 * secondsLeft is counted by the database clock, so the page needs no clock of its own to show a countdown.
 */
public class GroupBooking {

    public static final String STATUS_PENDING = "PENDING";
    public static final String STATUS_CONFIRMED = "CONFIRMED";

    /** One person in the group. The email is only shown to the organizer. */
    public static class Member {
        private final String name;
        private final String email;
        private final String response;
        private final boolean you;

        public Member(String name, String email, String response, boolean you) {
            this.name = name;
            this.email = email;
            this.response = response;
            this.you = you;
        }

        public String getName() {
            return name;
        }

        public String getEmail() {
            return email;
        }

        public String getResponse() {
            return response;
        }

        public boolean isYou() {
            return you;
        }
    }

    /** The table held for the group: where it is in the restaurant, so every member can see it. */
    public static class TableInfo {
        private final long id;
        private final int number;
        private final int seats;
        private final String area;
        private final String placement;

        public TableInfo(long id, int number, int seats, String area, String placement) {
            this.id = id;
            this.number = number;
            this.seats = seats;
            this.area = area;
            this.placement = placement;
        }

        public long getId() { return id; }
        public int getNumber() { return number; }
        public int getSeats() { return seats; }
        public String getArea() { return area; }
        public String getPlacement() { return placement; }
    }

    private final long id;
    private final String status;
    private final int guests;
    private final int acceptedCount;
    private final long restaurantId;
    private final String restaurantName;
    private final String city;
    private final long slotId;
    private final String startsAt;
    private final String endsAt;
    private final String organizerName;
    private final boolean organizer;
    private final String myResponse;
    private final long secondsLeft;
    private final Long reservationId;
    private List<Member> members;
    private TableInfo table;

    public GroupBooking(long id, String status, int guests, int acceptedCount, long restaurantId,
                        String restaurantName, String city, long slotId, String startsAt, String endsAt,
                        String organizerName, boolean organizer, String myResponse, long secondsLeft,
                        Long reservationId) {
        this.id = id;
        this.status = status;
        this.guests = guests;
        this.acceptedCount = acceptedCount;
        this.restaurantId = restaurantId;
        this.restaurantName = restaurantName;
        this.city = city;
        this.slotId = slotId;
        this.startsAt = startsAt;
        this.endsAt = endsAt;
        this.organizerName = organizerName;
        this.organizer = organizer;
        this.myResponse = myResponse;
        this.secondsLeft = secondsLeft;
        this.reservationId = reservationId;
    }

    public long getId() {
        return id;
    }

    public String getStatus() {
        return status;
    }

    public int getGuests() {
        return guests;
    }

    public int getAcceptedCount() {
        return acceptedCount;
    }

    public long getRestaurantId() {
        return restaurantId;
    }

    public String getRestaurantName() {
        return restaurantName;
    }

    public String getCity() {
        return city;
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

    public String getOrganizerName() {
        return organizerName;
    }

    public boolean isOrganizer() {
        return organizer;
    }

    public String getMyResponse() {
        return myResponse;
    }

    public long getSecondsLeft() {
        return secondsLeft;
    }

    public Long getReservationId() {
        return reservationId;
    }

    public List<Member> getMembers() {
        return members;
    }

    public void setMembers(List<Member> members) {
        this.members = members;
    }

    public TableInfo getTable() {
        return table;
    }

    public void setTable(TableInfo table) {
        this.table = table;
    }
}
