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

    private static final String SELECT_BOOKING = """
            SELECT r.id, r.status, r.guests,
                   rest.id AS restaurant_id, rest.name AS restaurant_name, rest.city,
                   s.id AS slot_id, s.starts_at, s.ends_at,
                   t.id AS table_id, t.table_number, t.capacity AS table_seats, t.placement AS table_placement,
                   a.name AS table_area
            FROM reservation r
            JOIN dining_table t ON t.id = r.table_id
            LEFT JOIN dining_area a ON a.id = t.area_id
            JOIN restaurant rest ON rest.id = t.restaurant_id
            JOIN dining_slot s ON s.id = r.slot_id
            WHERE r.customer_id = ?
            """;

    private static final String FIND_BY_CUSTOMER =
            SELECT_BOOKING + " ORDER BY s.starts_at DESC, r.id DESC";

    private static final String FIND_OWNED = SELECT_BOOKING + " AND r.id = ?";

    /** All reservations that belong to the given customer, newest slot first. */
    public List<Booking> findByCustomer(long customerId) throws SQLException {
        List<Booking> result = new ArrayList<>();
        try (Connection c = Database.getConnection();
             PreparedStatement ps = c.prepareStatement(FIND_BY_CUSTOMER)) {
            ps.setLong(1, customerId);
            try (ResultSet rs = ps.executeQuery()) {
                while (rs.next()) {
                    result.add(map(rs));
                }
            }
        }
        return result;
    }

    /**
     * One reservation, only if it belongs to the given customer. A reservation that does not exist and
     * one that belongs to somebody else both give an empty result, so ownership is never revealed.
     */
    public Optional<Booking> findOwned(long customerId, long reservationId) throws SQLException {
        try (Connection c = Database.getConnection();
             PreparedStatement ps = c.prepareStatement(FIND_OWNED)) {
            ps.setLong(1, customerId);
            ps.setLong(2, reservationId);
            try (ResultSet rs = ps.executeQuery()) {
                return rs.next() ? Optional.of(map(rs)) : Optional.empty();
            }
        }
    }

    private static Booking map(ResultSet rs) throws SQLException {
        Booking booking = new Booking(
                rs.getLong("id"),
                rs.getString("status"),
                rs.getInt("guests"),
                rs.getLong("restaurant_id"),
                rs.getString("restaurant_name"),
                rs.getString("city"),
                rs.getLong("slot_id"),
                rs.getObject("starts_at", LocalDateTime.class).toString(),
                rs.getObject("ends_at", LocalDateTime.class).toString());
        booking.setTable(new GroupBooking.TableInfo(rs.getLong("table_id"), rs.getInt("table_number"),
                rs.getInt("table_seats"), rs.getString("table_area"), rs.getString("table_placement")));
        return booking;
    }
}
