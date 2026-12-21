package it.unipi.dsmt.gatherseatweb.db;

import it.unipi.dsmt.gatherseatweb.model.GroupBooking;

import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.LocalDateTime;
import java.util.ArrayList;
import java.util.List;
import java.util.Optional;

/**
 * Read-only group queries. Everything that changes a group (create, respond, confirm, cancel, expire) goes
 * through RabbitMQ and the Erlang worker. A customer only ever sees groups they belong to: a group that does not
 * exist and one the customer is not in give the same empty result.
 */
public class GroupDao {

    private static final String SELECT_GROUP = """
            SELECT g.id,
                   CASE WHEN g.status = 'PENDING' AND g.deadline_at <= NOW() THEN 'EXPIRED' ELSE g.status END AS status,
                   g.guests, g.reservation_id, g.organizer_id, o.name AS organizer_name,
                   rest.id AS restaurant_id, rest.name AS restaurant_name, rest.city,
                   s.id AS slot_id, s.starts_at, s.ends_at,
                   t.id AS table_id, t.table_number, t.capacity AS table_seats, t.placement AS table_placement,
                   a.name AS table_area,
                   me.response AS my_response,
                   GREATEST(0, TIMESTAMPDIFF(SECOND, NOW(), g.deadline_at)) AS seconds_left,
                   (SELECT COUNT(*) FROM group_member x
                    WHERE x.group_id = g.id AND x.response = 'ACCEPTED') AS accepted_count
            FROM group_booking g
            JOIN group_member me ON me.group_id = g.id AND me.user_id = ?
            JOIN app_user o ON o.id = g.organizer_id
            JOIN restaurant rest ON rest.id = g.restaurant_id
            JOIN dining_slot s ON s.id = g.slot_id
            JOIN dining_table t ON t.id = g.table_id
            LEFT JOIN dining_area a ON a.id = t.area_id
            """;

    private static final String FIND_BY_MEMBER =
            SELECT_GROUP + " ORDER BY g.created_at DESC, g.id DESC LIMIT 50";

    private static final String FIND_ONE = SELECT_GROUP + " WHERE g.id = ?";

    private static final String MEMBERS = """
            SELECT u.id, u.name, u.email, m.response
            FROM group_member m
            JOIN app_user u ON u.id = m.user_id
            JOIN group_booking g ON g.id = m.group_id
            WHERE m.group_id = ?
            ORDER BY (u.id = g.organizer_id) DESC, u.name, u.id
            """;

    /** The customer's groups, as organizer or invitee, newest first. Members are not loaded. */
    public List<GroupBooking> findByMember(long userId) throws SQLException {
        List<GroupBooking> result = new ArrayList<>();
        try (Connection c = Database.getConnection();
             PreparedStatement ps = c.prepareStatement(FIND_BY_MEMBER)) {
            ps.setLong(1, userId);
            try (ResultSet rs = ps.executeQuery()) {
                while (rs.next()) {
                    result.add(map(rs, userId));
                }
            }
        }
        return result;
    }

    /** One group with its members, only if the customer belongs to it. */
    public Optional<GroupBooking> findForMember(long userId, long groupId) throws SQLException {
        try (Connection c = Database.getConnection()) {
            GroupBooking group;
            try (PreparedStatement ps = c.prepareStatement(FIND_ONE)) {
                ps.setLong(1, userId);
                ps.setLong(2, groupId);
                try (ResultSet rs = ps.executeQuery()) {
                    if (!rs.next()) {
                        return Optional.empty();
                    }
                    group = map(rs, userId);
                }
            }
            List<GroupBooking.Member> members = new ArrayList<>();
            try (PreparedStatement ps = c.prepareStatement(MEMBERS)) {
                ps.setLong(1, groupId);
                try (ResultSet rs = ps.executeQuery()) {
                    while (rs.next()) {
                        // emails are for the organizer only: invitees see names
                        members.add(new GroupBooking.Member(
                                rs.getString("name"),
                                group.isOrganizer() ? rs.getString("email") : null,
                                rs.getString("response"),
                                rs.getLong("id") == userId));
                    }
                }
            }
            group.setMembers(members);
            return Optional.of(group);
        }
    }

    private static GroupBooking map(ResultSet rs, long userId) throws SQLException {
        long reservationId = rs.getLong("reservation_id");
        Long reservation = rs.wasNull() ? null : reservationId;
        GroupBooking group = new GroupBooking(
                rs.getLong("id"),
                rs.getString("status"),
                rs.getInt("guests"),
                rs.getInt("accepted_count"),
                rs.getLong("restaurant_id"),
                rs.getString("restaurant_name"),
                rs.getString("city"),
                rs.getLong("slot_id"),
                rs.getObject("starts_at", LocalDateTime.class).toString(),
                rs.getObject("ends_at", LocalDateTime.class).toString(),
                rs.getString("organizer_name"),
                rs.getLong("organizer_id") == userId,
                rs.getString("my_response"),
                rs.getLong("seconds_left"),
                reservation);
        group.setTable(new GroupBooking.TableInfo(
                rs.getLong("table_id"), rs.getInt("table_number"), rs.getInt("table_seats"),
                rs.getString("table_area"), rs.getString("table_placement")));
        return group;
    }
}
