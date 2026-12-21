package it.unipi.dsmt.gatherseatweb.db;

import it.unipi.dsmt.gatherseatweb.model.FloorPlan;

import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.LocalDateTime;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Optional;

/**
 * Read-only floor plan of a restaurant for one slot. A table is taken when it has a row in table_allocation for
 * the slot (the same rule the booking procedures use), so this always agrees with what a booking would find.
 */
public class FloorDao {

    private static final String SLOT = """
            SELECT r.name, s.starts_at, s.ends_at
            FROM restaurant r
            JOIN restaurant_slot rs ON rs.restaurant_id = r.id
            JOIN dining_slot s ON s.id = rs.slot_id
            WHERE r.id = ? AND s.id = ? AND s.starts_at > NOW()
            """;

    private static final String TABLES = """
            SELECT a.id AS area_id, a.name AS area_name, a.kind AS area_kind,
                   t.id, t.table_number, t.capacity, t.shape, t.placement,
                   t.pos_col, t.pos_row, t.width, t.height,
                   al.id IS NOT NULL AS taken,
                   (EXISTS (SELECT 1 FROM reservation m
                            WHERE m.id = al.reservation_id AND m.customer_id = ? AND m.status = 'CONFIRMED')
                    OR EXISTS (SELECT 1 FROM group_member gm
                               WHERE gm.group_id = al.group_id AND gm.user_id = ?)) AS mine
            FROM dining_table t
            LEFT JOIN dining_area a ON a.id = t.area_id
            LEFT JOIN table_allocation al ON al.table_id = t.id AND al.slot_id = ?
            WHERE t.restaurant_id = ?
            ORDER BY COALESCE(a.sort_order, 2147483647), COALESCE(a.id, 0), t.table_number
            """;

    /** The floor for the slot, or empty when the restaurant does not offer that upcoming slot. */
    public Optional<FloorPlan> load(long customerId, long restaurantId, long slotId, int guests) throws SQLException {
        try (Connection c = Database.getConnection()) {
            FloorPlan plan;
            try (PreparedStatement ps = c.prepareStatement(SLOT)) {
                ps.setLong(1, restaurantId);
                ps.setLong(2, slotId);
                try (ResultSet rs = ps.executeQuery()) {
                    if (!rs.next()) {
                        return Optional.empty();
                    }
                    plan = new FloorPlan(restaurantId, rs.getString("name"), slotId,
                            rs.getObject("starts_at", LocalDateTime.class).toString(),
                            rs.getObject("ends_at", LocalDateTime.class).toString(), guests);
                }
            }
            Map<Long, FloorPlan.Area> areas = new LinkedHashMap<>();
            try (PreparedStatement ps = c.prepareStatement(TABLES)) {
                ps.setLong(1, customerId);
                ps.setLong(2, customerId);
                ps.setLong(3, slotId);
                ps.setLong(4, restaurantId);
                try (ResultSet rs = ps.executeQuery()) {
                    while (rs.next()) {
                        long areaId = rs.getLong("area_id");
                        boolean noArea = rs.wasNull();
                        FloorPlan.Area area = areas.computeIfAbsent(noArea ? 0L : areaId, id -> {
                            try {
                                return noArea ? new FloorPlan.Area(0, "Tables", "HALL")
                                        : new FloorPlan.Area(id, rs.getString("area_name"), rs.getString("area_kind"));
                            } catch (SQLException e) {
                                throw new IllegalStateException(e);
                            }
                        });
                        int seats = rs.getInt("capacity");
                        area.getTables().add(new FloorPlan.Table(
                                rs.getLong("id"), rs.getInt("table_number"), seats,
                                rs.getString("shape"), rs.getString("placement"),
                                rs.getInt("pos_col"), rs.getInt("pos_row"),
                                rs.getInt("width"), rs.getInt("height"),
                                FloorPlan.stateOf(rs.getBoolean("taken"), rs.getBoolean("mine"), seats, guests)));
                    }
                }
            } catch (IllegalStateException e) {
                if (e.getCause() instanceof SQLException sql) {
                    throw sql;
                }
                throw e;
            }
            plan.getAreas().addAll(areas.values());
            plan.finish();
            return Optional.of(plan);
        }
    }
}
