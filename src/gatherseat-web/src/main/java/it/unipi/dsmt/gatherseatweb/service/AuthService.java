package it.unipi.dsmt.gatherseatweb.service;

import at.favre.lib.crypto.bcrypt.BCrypt;
import it.unipi.dsmt.gatherseatweb.db.UserDao;
import it.unipi.dsmt.gatherseatweb.model.User;

import java.nio.charset.StandardCharsets;
import java.sql.SQLException;
import java.util.Locale;
import java.util.Optional;
import java.util.regex.Pattern;

public class AuthService {

    /** Thrown with a message that is safe to show to the user. */
    public static class AuthException extends Exception {
        public AuthException(String message) {
            super(message);
        }
    }

    private static final int BCRYPT_COST = 12;
    private static final int MIN_PASSWORD = 8;
    private static final int MAX_PASSWORD_BYTES = 72; // bcrypt ignores anything longer
    private static final Pattern EMAIL = Pattern.compile("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$");

    /** Verified against when the email is unknown, so timing does not reveal which emails exist. */
    private static final String DUMMY_HASH =
            BCrypt.withDefaults().hashToString(BCRYPT_COST, "dummy-password".toCharArray());

    private final UserDao users;

    public AuthService(UserDao users) {
        this.users = users;
    }

    public static String normalizeEmail(String email) {
        return email == null ? "" : email.trim().toLowerCase(Locale.ROOT);
    }

    /** Validates registration input. Returns the normalized email; throws AuthException on bad input. */
    public static String validateRegistration(String name, String email, String password, String role)
            throws AuthException {
        if (name == null || name.isBlank() || name.trim().length() > 100) {
            throw new AuthException("Enter your name (up to 100 characters).");
        }
        String normalized = normalizeEmail(email);
        if (normalized.length() > 255 || !EMAIL.matcher(normalized).matches()) {
            throw new AuthException("Enter a valid email address.");
        }
        if (password == null || password.length() < MIN_PASSWORD) {
            throw new AuthException("Password must be at least " + MIN_PASSWORD + " characters.");
        }
        if (password.getBytes(StandardCharsets.UTF_8).length > MAX_PASSWORD_BYTES) {
            throw new AuthException("Password is too long (maximum " + MAX_PASSWORD_BYTES + " bytes).");
        }
        if (!User.ROLE_CUSTOMER.equals(role) && !User.ROLE_MANAGER.equals(role)) {
            throw new AuthException("Choose an account type.");
        }
        return normalized;
    }

    public static String hashPassword(String password) {
        return BCrypt.withDefaults().hashToString(BCRYPT_COST, password.toCharArray());
    }

    public static boolean verifyPassword(String password, String hash) {
        if (hash == null || password == null) {
            return false;
        }
        try {
            return BCrypt.verifyer().verify(password.toCharArray(), hash).verified;
        } catch (RuntimeException e) {
            return false; // malformed stored hash
        }
    }

    public User register(String name, String email, String password, String role)
            throws AuthException, SQLException {
        String normalized = validateRegistration(name, email, password, role);
        try {
            return users.insert(name.trim(), normalized, hashPassword(password), role);
        } catch (SQLException e) {
            if (e.getErrorCode() == UserDao.MYSQL_DUPLICATE_KEY) {
                throw new AuthException("That email is already registered.");
            }
            throw e;
        }
    }

    /** Returns the user (without hash) if the credentials are valid, otherwise empty. */
    public Optional<User> authenticate(String email, String password) throws SQLException {
        Optional<User> found = users.findByEmail(normalizeEmail(email));
        if (found.isEmpty()) {
            verifyPassword(password, DUMMY_HASH);
            return Optional.empty();
        }
        User u = found.get();
        if (!verifyPassword(password, u.getPasswordHash())) {
            return Optional.empty();
        }
        return Optional.of(u.toSessionUser());
    }
}
