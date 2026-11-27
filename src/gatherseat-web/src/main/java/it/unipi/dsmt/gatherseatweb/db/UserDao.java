package it.unipi.dsmt.gatherseatweb.db;

import it.unipi.dsmt.gatherseatweb.model.User;

import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Statement;
import java.util.Optional;

public class UserDao {

    /** MySQL duplicate-key error code (unique email). */
    public static final int MYSQL_DUPLICATE_KEY = 1062;

    public Optional<User> findByEmail(String email) throws SQLException {
        String sql = "SELECT id, name, email, password_hash, role FROM app_user WHERE email = ?";
        try (Connection c = Database.getConnection();
             PreparedStatement ps = c.prepareStatement(sql)) {
            ps.setString(1, email);
            try (ResultSet rs = ps.executeQuery()) {
                if (!rs.next()) {
                    return Optional.empty();
                }
                User u = new User(rs.getLong("id"), rs.getString("name"),
                        rs.getString("email"), rs.getString("role"));
                u.setPasswordHash(rs.getString("password_hash"));
                return Optional.of(u);
            }
        }
    }

    /**
     * Inserts a new user. Throws SQLException with error code {@link #MYSQL_DUPLICATE_KEY}
     * when the email is already registered.
     */
    public User insert(String name, String email, String passwordHash, String role) throws SQLException {
        String sql = "INSERT INTO app_user (name, email, password_hash, role) VALUES (?, ?, ?, ?)";
        try (Connection c = Database.getConnection();
             PreparedStatement ps = c.prepareStatement(sql, Statement.RETURN_GENERATED_KEYS)) {
            ps.setString(1, name);
            ps.setString(2, email);
            ps.setString(3, passwordHash);
            ps.setString(4, role);
            ps.executeUpdate();
            try (ResultSet keys = ps.getGeneratedKeys()) {
                keys.next();
                return new User(keys.getLong(1), name, email, role);
            }
        }
    }
}
