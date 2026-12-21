package it.unipi.dsmt.gatherseatweb.security;

import it.unipi.dsmt.gatherseatweb.model.User;

import java.util.Locale;
import java.util.Set;

/**
 * Single place that decides who may open which path. Pure logic (no servlet types) so it is easy to test.
 *
 * Rules, in order:
 *  1. Public paths (login, register, static assets, health) are open to everyone.
 *  2. Everything else needs a signed-in user.
 *  3. /staff/** and /api/staff/** are for MANAGER only. (Not /manager: Tomcat's own Manager
 *     application owns that URL space when it is deployed, e.g. in IntelliJ's Tomcat.)
 *  4. Customer pages and APIs (restaurants, my bookings, booking actions) are for CUSTOMER only.
 *  5. Any other path needs a signed-in user of any role (deny anonymous by default).
 */
public final class AccessPolicy {

    public enum Decision { ALLOW, UNAUTHENTICATED, FORBIDDEN }

    private static final Set<String> PUBLIC_EXACT = Set.of(
            "", "/", "/index.jsp", "/register.jsp", "/login", "/register", "/logout",
            "/api/health", "/favicon.ico");

    private static final Set<String> PUBLIC_PREFIX = Set.of("/assets");

    private static final Set<String> MANAGER_PREFIX = Set.of("/staff", "/api/staff");

    private static final Set<String> CUSTOMER_PREFIX = Set.of(
            "/restaurants.jsp", "/my-bookings.jsp", "/api/restaurants", "/api/availability", "/api/floor",
            "/api/my-bookings", "/api/bookings", "/api/groups", "/group.jsp", "/groups.jsp");

    private AccessPolicy() {
    }

    public static Decision decide(String rawPath, User user) {
        // Lower-case so "/STAFF/home.jsp" cannot slip past the prefix checks on case-insensitive file systems.
        String path = rawPath == null ? "" : rawPath.toLowerCase(Locale.ROOT);

        if (PUBLIC_EXACT.contains(path) || matchesPrefix(path, PUBLIC_PREFIX)) {
            return Decision.ALLOW;
        }
        if (user == null) {
            return Decision.UNAUTHENTICATED;
        }
        if (matchesPrefix(path, MANAGER_PREFIX)) {
            return User.ROLE_MANAGER.equals(user.getRole()) ? Decision.ALLOW : Decision.FORBIDDEN;
        }
        if (matchesPrefix(path, CUSTOMER_PREFIX)) {
            return User.ROLE_CUSTOMER.equals(user.getRole()) ? Decision.ALLOW : Decision.FORBIDDEN;
        }
        return Decision.ALLOW;
    }

    public static boolean isApi(String path) {
        return path != null && path.toLowerCase(Locale.ROOT).startsWith("/api/");
    }

    private static boolean matchesPrefix(String path, Set<String> prefixes) {
        for (String p : prefixes) {
            if (path.equals(p) || path.startsWith(p + "/")) {
                return true;
            }
        }
        return false;
    }
}
