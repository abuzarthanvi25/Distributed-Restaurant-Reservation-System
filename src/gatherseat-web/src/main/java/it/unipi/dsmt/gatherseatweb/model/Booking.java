package it.unipi.dsmt.gatherseatweb.model;

/** A customer's reservation as shown on the My bookings page. Times are local, ISO-8601 strings. */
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
    /** The table of the reservation (number, seats, area, placement). */
    private GroupBooking.TableInfo table;

    public Booking(long id, String status, int guests, long restaurantId, String restaurantName,
                   String city, long slotId, String startsAt, String endsAt) {
        this.id = id;
        this.status = status;
        this.guests = guests;
        this.restaurantId = restaurantId;
        this.restaurantName = restaurantName;
        this.city = city;
        this.slotId = slotId;
        this.startsAt = startsAt;
        this.endsAt = endsAt;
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

    public GroupBooking.TableInfo getTable() {
        return table;
    }

    public void setTable(GroupBooking.TableInfo table) {
        this.table = table;
    }
}
