package it.unipi.dsmt.gatherseatweb.db;

import it.unipi.dsmt.gatherseatweb.model.Booking;
import it.unipi.dsmt.gatherseatweb.model.GroupBooking;

import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.LocalDateTime;
import java.util.ArrayList;
import java.util.List;
import java.util.Optional;

/** Read-only booking queries. Writes (book, cancel) go through RabbitMQ and the Erlang worker. */
public class BookingDao {

    @FunctionalInterface
    interface ConnectionSupplier {
        Connection get() throws SQLException;
    }

    private static final String SELECT_BOOKING = """
            SELECT r.id, r.status, r.guests,
                   rest.id AS restaurant_id, rest.name AS restaurant_name, rest.city,
                   s.id AS slot_id, s.starts_at, s.ends_at,
                   t.id AS table_id, t.table_number, t.capacity AS table_seats, t.placement AS table_placement,
                   a.name AS table_area,
                   g.id AS group_id,
                   o.name AS organizer_name,
                   (r.customer_id = ?) AS is_owned
            FROM reservation r
            JOIN dining_table t ON t.id = r.table_id
            LEFT JOIN dining_area a ON a.id = t.area_id
            JOIN restaurant rest ON rest.id = t.restaurant_id
            JOIN dining_slot s ON s.id = r.slot_id
            LEFT JOIN group_booking g ON g.reservation_id = r.id
            LEFT JOIN app_user o ON o.id = g.organizer_id
            """;

    /**
     * All reservations owned by the customer plus confirmed group reservations where the customer is an
     * accepted group member. Uses EXISTS on group_member and UNIQUE group_booking.reservation_id so no
     * reservation can appear more than once (even for an organizer who is also an accepted member).
     */
    static final String FIND_BY_CUSTOMER = SELECT_BOOKING + """
            WHERE r.customer_id = ?
               OR (
                   r.status = 'CONFIRMED'
                   AND g.id IS NOT NULL
                   AND g.status = 'CONFIRMED'
                   AND EXISTS (
                       SELECT 1
                       FROM group_member gm
                       WHERE gm.group_id = g.id
                         AND gm.user_id = ?
                         AND gm.response = 'ACCEPTED'
                   )
               )
            ORDER BY s.starts_at DESC, r.id DESC
            """;

    /** Strictly owner-only lookup used for cancellation authorization (never matches shared members). */
    static final String FIND_OWNED = SELECT_BOOKING + " WHERE r.customer_id = ? AND r.id = ?";

    private final ConnectionSupplier connections;

    public BookingDao() {
        this(Database::getConnection);
    }

    BookingDao(ConnectionSupplier connections) {
        this.connections = connections;
    }

    /**
     * All reservations owned by the customer plus confirmed group reservations where the customer is an
     * accepted member, newest slot first, without duplicates.
     */
    public List<Booking> findByCustomer(long customerId) throws SQLException {
        List<Booking> result = new ArrayList<>();
        try (Connection c = connections.get();
             PreparedStatement ps = c.prepareStatement(FIND_BY_CUSTOMER)) {
            ps.setLong(1, customerId);
            ps.setLong(2, customerId);
            ps.setLong(3, customerId);
            try (ResultSet rs = ps.executeQuery()) {
                while (rs.next()) {
                    result.add(map(rs));
                }
            }
        }
        return result;
    }

    /**
     * One reservation, only if it belongs to the given customer (reservation.customer_id = customerId).
     * Shared group members, missing reservations, and reservations owned by someone else all return empty
     * so owner-only cancellation is enforced and ownership is never revealed.
     */
    public Optional<Booking> findOwned(long customerId, long reservationId) throws SQLException {
        try (Connection c = connections.get();
             PreparedStatement ps = c.prepareStatement(FIND_OWNED)) {
            ps.setLong(1, customerId);
            ps.setLong(2, customerId);
            ps.setLong(3, reservationId);
            try (ResultSet rs = ps.executeQuery()) {
                return rs.next() ? Optional.of(map(rs)) : Optional.empty();
            }
        }
    }

    private static Booking map(ResultSet rs) throws SQLException {
        long gid = rs.getLong("group_id");
        Long groupId = rs.wasNull() ? null : gid;
        Booking booking = new Booking(
                rs.getLong("id"),
                rs.getString("status"),
                rs.getInt("guests"),
                rs.getLong("restaurant_id"),
                rs.getString("restaurant_name"),
                rs.getString("city"),
                rs.getLong("slot_id"),
                rs.getObject("starts_at", LocalDateTime.class).toString(),
                rs.getObject("ends_at", LocalDateTime.class).toString(),
                rs.getBoolean("is_owned"),
                groupId,
                rs.getString("organizer_name"));
        booking.setTable(new GroupBooking.TableInfo(rs.getLong("table_id"), rs.getInt("table_number"),
                rs.getInt("table_seats"), rs.getString("table_area"), rs.getString("table_placement")));
        return booking;
    }
}
