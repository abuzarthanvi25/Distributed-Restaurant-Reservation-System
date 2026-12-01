package it.unipi.dsmt.gatherseatweb.db;

import it.unipi.dsmt.gatherseatweb.model.Restaurant;
import it.unipi.dsmt.gatherseatweb.model.RestaurantAvailability;

import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Timestamp;
import java.time.LocalDate;
import java.time.LocalDateTime;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/** Read-only restaurant and availability queries. Booking itself goes through RabbitMQ and the Erlang worker. */
public class RestaurantDao {

    /**
     * One row per restaurant and slot on the day (or one row with no slot when the restaurant has none that day).
     * Only future slots are listed. "has_table" asks whether a free table fits the party right now; it is
     * advisory because another customer can take it before the booking command arrives.
     */
    private static final String AVAILABILITY = """
            SELECT r.id, r.name, r.city,
                   (SELECT COALESCE(MAX(t.capacity), 0) FROM dining_table t WHERE t.restaurant_id = r.id) AS largest_table,
                   ds.slot_id, ds.starts_at, ds.ends_at,
                   EXISTS (
                       SELECT 1 FROM dining_table t
                       WHERE t.restaurant_id = r.id
                         AND t.capacity >= ?
                         AND NOT EXISTS (
                             SELECT 1 FROM table_allocation a
                             WHERE a.table_id = t.id AND a.slot_id = ds.slot_id)
                   ) AS has_table,
                   EXISTS (
                       SELECT 1 FROM reservation m
                       JOIN dining_table mt ON mt.id = m.table_id
                       WHERE m.customer_id = ? AND m.slot_id = ds.slot_id AND m.status = 'CONFIRMED'
                         AND mt.restaurant_id = r.id
                   ) OR EXISTS (
                       SELECT 1 FROM group_member gm
                       JOIN group_booking g ON g.id = gm.group_id
                       WHERE gm.user_id = ? AND gm.response = 'ACCEPTED' AND g.slot_id = ds.slot_id
                         AND g.restaurant_id = r.id
                         AND (g.status = 'CONFIRMED' OR (g.status = 'PENDING' AND g.deadline_at > NOW()))
                   ) AS booked_here,
                   EXISTS (
                       SELECT 1 FROM reservation m
                       WHERE m.customer_id = ? AND m.slot_id = ds.slot_id AND m.status = 'CONFIRMED'
                   ) OR EXISTS (
                       SELECT 1 FROM group_member gm
                       JOIN group_booking g ON g.id = gm.group_id
                       WHERE gm.user_id = ? AND gm.response = 'ACCEPTED' AND g.slot_id = ds.slot_id
                         AND (g.status = 'CONFIRMED' OR (g.status = 'PENDING' AND g.deadline_at > NOW()))
                   ) AS booked_any
            FROM restaurant r
            LEFT JOIN (
                SELECT rs.restaurant_id, s.id AS slot_id, s.starts_at, s.ends_at
                FROM restaurant_slot rs
                JOIN dining_slot s ON s.id = rs.slot_id
                WHERE s.starts_at >= ? AND s.starts_at < ? AND s.starts_at > NOW()
            ) ds ON ds.restaurant_id = r.id
            ORDER BY r.city, r.name, r.id, ds.starts_at
            """;

    private static final String EARLIEST_SLOT_DATE = """
            SELECT MIN(DATE(s.starts_at))
            FROM dining_slot s
            WHERE s.starts_at > NOW()
              AND EXISTS (SELECT 1 FROM restaurant_slot rs WHERE rs.slot_id = s.id)
            """;

    private static final String SLOT_OFFERED = """
            SELECT 1
            FROM restaurant_slot rs
            JOIN dining_slot s ON s.id = rs.slot_id
            WHERE rs.restaurant_id = ? AND rs.slot_id = ? AND s.starts_at > NOW()
            """;

    public List<Restaurant> findAll() throws SQLException {
        List<Restaurant> result = new ArrayList<>();
        try (Connection c = Database.getConnection();
             PreparedStatement ps = c.prepareStatement("SELECT id, name, city FROM restaurant ORDER BY city, name, id");
             ResultSet rs = ps.executeQuery()) {
            while (rs.next()) {
                result.add(new Restaurant(rs.getLong("id"), rs.getString("name"), rs.getString("city")));
            }
        }
        return result;
    }

    /** Every restaurant with its slots on {@code date} as seen by {@code customerId} for a party of {@code guests}. */
    public List<RestaurantAvailability> findAvailability(long customerId, LocalDate date, int guests)
            throws SQLException {
        Map<Long, RestaurantAvailability> byRestaurant = new LinkedHashMap<>();
        try (Connection c = Database.getConnection();
             PreparedStatement ps = c.prepareStatement(AVAILABILITY)) {
            ps.setInt(1, guests);
            ps.setLong(2, customerId);
            ps.setLong(3, customerId);
            ps.setLong(4, customerId);
            ps.setLong(5, customerId);
            ps.setTimestamp(6, Timestamp.valueOf(date.atStartOfDay()));
            ps.setTimestamp(7, Timestamp.valueOf(date.plusDays(1).atStartOfDay()));
            try (ResultSet rs = ps.executeQuery()) {
                while (rs.next()) {
                    int largestTable = rs.getInt("largest_table");
                    RestaurantAvailability restaurant = byRestaurant.computeIfAbsent(rs.getLong("id"), id -> {
                        try {
                            return new RestaurantAvailability(id, rs.getString("name"), rs.getString("city"),
                                    largestTable);
                        } catch (SQLException e) {
                            throw new IllegalStateException(e);
                        }
                    });
                    long slotId = rs.getLong("slot_id");
                    if (!rs.wasNull()) {
                        restaurant.getSlots().add(new RestaurantAvailability.Slot(
                                slotId,
                                rs.getObject("starts_at", LocalDateTime.class).toString(),
                                rs.getObject("ends_at", LocalDateTime.class).toString(),
                                RestaurantAvailability.stateOf(
                                        rs.getBoolean("booked_here"), rs.getBoolean("booked_any"),
                                        largestTable, guests, rs.getBoolean("has_table"))));
                    }
                }
            }
        } catch (IllegalStateException e) {
            if (e.getCause() instanceof SQLException sql) {
                throw sql;
            }
            throw e;
        }
        return new ArrayList<>(byRestaurant.values());
    }

    /** Date of the first upcoming slot that some restaurant offers, or today if there is none. */
    public LocalDate earliestSlotDate() throws SQLException {
        try (Connection c = Database.getConnection();
             PreparedStatement ps = c.prepareStatement(EARLIEST_SLOT_DATE);
             ResultSet rs = ps.executeQuery()) {
            if (rs.next() && rs.getDate(1) != null) {
                return rs.getDate(1).toLocalDate();
            }
        }
        return LocalDate.now();
    }

    /** Whether the restaurant offers the slot and it has not started yet. */
    public boolean isSlotOffered(long restaurantId, long slotId) throws SQLException {
        try (Connection c = Database.getConnection();
             PreparedStatement ps = c.prepareStatement(SLOT_OFFERED)) {
            ps.setLong(1, restaurantId);
            ps.setLong(2, slotId);
            try (ResultSet rs = ps.executeQuery()) {
                return rs.next();
            }
        }
    }
}
