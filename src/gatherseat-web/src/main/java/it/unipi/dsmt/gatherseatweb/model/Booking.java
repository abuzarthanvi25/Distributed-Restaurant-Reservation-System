package it.unipi.dsmt.gatherseatweb.model;

/**
 * A reservation shown on the My bookings page (either owned by the signed-in customer or a
 * confirmed group reservation in which the customer is an accepted member). Times are local ISO-8601 strings.
 */
public class Booking {

    public static final String STATUS_CONFIRMED = "CONFIRMED";
    public static final String STATUS_CANCELLED = "CANCELLED";

    private long id;
    private String status;
    private int guests;
    private long restaurantId;
    private String restaurantName;
    private String city;
    private long slotId;
    private String startsAt;
    private String endsAt;
    /** True when reservation.customer_id equals the signed-in user; false for shared group bookings. */
    private boolean owned;
    /** True when the signed-in user is an accepted invited member of a confirmed group booking. */
    private boolean shared;
    /** True when the signed-in user is allowed to cancel this reservation (owner + confirmed). */
    private boolean canCancel;
    /** Linked group_booking.id when this reservation was created from a group booking, otherwise null. */
    private Long groupId;
    /** Organizer's display name when linked to a group booking, otherwise null. */
    private String organizerName;
    /** The table of the reservation (number, seats, area, placement). */
    private GroupBooking.TableInfo table;

    public Booking(long id, String status, int guests, long restaurantId, String restaurantName,
                   String city, long slotId, String startsAt, String endsAt) {
        this(id, status, guests, restaurantId, restaurantName, city, slotId, startsAt, endsAt, true, null, null);
    }

    public Booking(long id, String status, int guests, long restaurantId, String restaurantName,
                   String city, long slotId, String startsAt, String endsAt,
                   boolean owned, Long groupId, String organizerName) {
        this.id = id;
        this.status = status;
        this.guests = guests;
        this.restaurantId = restaurantId;
        this.restaurantName = restaurantName;
        this.city = city;
        this.slotId = slotId;
        this.startsAt = startsAt;
        this.endsAt = endsAt;
        this.owned = owned;
        this.shared = !owned;
        this.canCancel = owned && STATUS_CONFIRMED.equals(status);
        this.groupId = groupId;
        this.organizerName = organizerName;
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

    public boolean isOwned() {
        return owned;
    }

    public boolean isShared() {
        return shared;
    }

    public boolean isCanCancel() {
        return canCancel;
    }

    public Long getGroupId() {
        return groupId;
    }

    public String getOrganizerName() {
        return organizerName;
    }

    public GroupBooking.TableInfo getTable() {
        return table;
    }

    public void setTable(GroupBooking.TableInfo table) {
        this.table = table;
    }
}
