package it.unipi.dsmt.gatherseatweb.db;

import it.unipi.dsmt.gatherseatweb.model.Booking;

import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.LocalDateTime;
import java.util.ArrayList;
import java.util.List;

/** Read-only booking queries. Writes (book, cancel) go through RabbitMQ and the Erlang worker. */
public class BookingDao {

    private static final String FIND_BY_CUSTOMER = """
            SELECT r.id, r.status, r.guests,
                   rest.id AS restaurant_id, rest.name AS restaurant_name, rest.city,
                   s.id AS slot_id, s.starts_at, s.ends_at
            FROM reservation r
            JOIN dining_table t ON t.id = r.table_id
            JOIN restaurant rest ON rest.id = t.restaurant_id
            JOIN dining_slot s ON s.id = r.slot_id
            WHERE r.customer_id = ?
            ORDER BY s.starts_at DESC, r.id DESC
            """;

    /** All reservations that belong to the given customer, newest slot first. */
    public List<Booking> findByCustomer(long customerId) throws SQLException {
        List<Booking> result = new ArrayList<>();
        try (Connection c = Database.getConnection();
             PreparedStatement ps = c.prepareStatement(FIND_BY_CUSTOMER)) {
            ps.setLong(1, customerId);
            try (ResultSet rs = ps.executeQuery()) {
                while (rs.next()) {
                    result.add(new Booking(
                            rs.getLong("id"),
                            rs.getString("status"),
                            rs.getInt("guests"),
                            rs.getLong("restaurant_id"),
                            rs.getString("restaurant_name"),
                            rs.getString("city"),
                            rs.getLong("slot_id"),
                            rs.getObject("starts_at", LocalDateTime.class).toString(),
                            rs.getObject("ends_at", LocalDateTime.class).toString()));
                }
            }
        }
        return result;
    }
}
