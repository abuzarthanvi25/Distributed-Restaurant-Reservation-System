package it.unipi.dsmt.gatherseatweb.db;

import it.unipi.dsmt.gatherseatweb.model.Notification;

import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.Instant;
import java.util.ArrayList;
import java.util.List;

/**
 * A customer's own notifications. The booking and group procedures create them (inside their transactions); the
 * web app only lists them and marks them read. Marking read is the one write done here: it is personal display
 * state, safe to repeat, and has nothing to do with bookings, so it does not go through the worker.
 */
public class NotificationDao {

    private static final String LATEST = """
            SELECT id, type, message, link, UNIX_TIMESTAMP(created_at) AS created_epoch, read_at
            FROM notification
            WHERE user_id = ?
            ORDER BY id DESC
            LIMIT ?
            """;

    private static final String UNREAD = "SELECT COUNT(*) FROM notification WHERE user_id = ? AND read_at IS NULL";

    private static final String MARK_READ =
            "UPDATE notification SET read_at = NOW() WHERE user_id = ? AND read_at IS NULL AND id <= ?";

    /** The newest notifications first. */
    public List<Notification> latest(long userId, int limit) throws SQLException {
        List<Notification> result = new ArrayList<>();
        try (Connection c = Database.getConnection();
             PreparedStatement ps = c.prepareStatement(LATEST)) {
            ps.setLong(1, userId);
            ps.setInt(2, limit);
            try (ResultSet rs = ps.executeQuery()) {
                while (rs.next()) {
                    result.add(new Notification(
                            rs.getLong("id"),
                            rs.getString("type"),
                            rs.getString("message"),
                            rs.getString("link"),
                            Instant.ofEpochSecond(rs.getLong("created_epoch")).toString(),
                            rs.getObject("read_at") != null));
                }
            }
        }
        return result;
    }

    public int unreadCount(long userId) throws SQLException {
        try (Connection c = Database.getConnection();
             PreparedStatement ps = c.prepareStatement(UNREAD)) {
            ps.setLong(1, userId);
            try (ResultSet rs = ps.executeQuery()) {
                return rs.next() ? rs.getInt(1) : 0;
            }
        }
    }

    /**
     * Marks the customer's notifications up to {@code upToId} as read. Newer ones stay unread, so something that
     * arrived after the page loaded its list is not lost.
     */
    public void markRead(long userId, long upToId) throws SQLException {
        try (Connection c = Database.getConnection();
             PreparedStatement ps = c.prepareStatement(MARK_READ)) {
            ps.setLong(1, userId);
            ps.setLong(2, upToId);
            ps.executeUpdate();
        }
    }
}
