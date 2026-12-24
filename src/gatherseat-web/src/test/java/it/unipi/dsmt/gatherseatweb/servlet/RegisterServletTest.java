package it.unipi.dsmt.gatherseatweb.servlet;

import it.unipi.dsmt.gatherseatweb.db.UserDao;
import it.unipi.dsmt.gatherseatweb.model.User;
import it.unipi.dsmt.gatherseatweb.security.AccessPolicy;
import it.unipi.dsmt.gatherseatweb.service.AuthService;
import jakarta.servlet.RequestDispatcher;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import jakarta.servlet.http.HttpSession;
import org.junit.jupiter.api.Test;

import java.lang.reflect.Proxy;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.concurrent.atomic.AtomicReference;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertTrue;

class RegisterServletTest {

    private static final class RecordingUserDao extends UserDao {
        final List<User> inserted = new ArrayList<>();
        private final Map<String, User> byEmail = new HashMap<>();
        private long nextId = 100L;

        void seed(User user) {
            byEmail.put(user.getEmail(), user);
        }

        @Override
        public Optional<User> findByEmail(String email) {
            return Optional.ofNullable(byEmail.get(email));
        }

        @Override
        public User insert(String name, String email, String passwordHash, String role) {
            User created = new User(nextId++, name, email, role);
            created.setPasswordHash(passwordHash);
            inserted.add(created);
            byEmail.put(email, created);
            return new User(created.getId(), name, email, role);
        }
    }

    @Test
    void registersCustomerWhenNoRoleParameterIsProvided() throws Exception {
        RecordingUserDao dao = new RecordingUserDao();
        RegisterServlet servlet = new RegisterServlet(new AuthService(dao));

        Map<String, String> params = Map.of(
                "name", "Alice Customer",
                "email", "alice@gatherseat.test",
                "password", "StrongPass#2026");
        TestHttpExchange ex = invokePost(servlet, params);

        assertEquals(1, dao.inserted.size());
        assertEquals(User.ROLE_CUSTOMER, dao.inserted.get(0).getRole());
        assertEquals("/restaurants.jsp", ex.redirectedTo.get());
        User sessionUser = (User) ex.sessionAttributes.get("user");
        assertNotNull(sessionUser);
        assertEquals(User.ROLE_CUSTOMER, sessionUser.getRole());
    }

    @Test
    void ignoresClientSuppliedManagerRoleAndEnforcesCustomerRole() throws Exception {
        RecordingUserDao dao = new RecordingUserDao();
        RegisterServlet servlet = new RegisterServlet(new AuthService(dao));

        Map<String, String> params = Map.of(
                "name", "Tampered User",
                "email", "tampered@gatherseat.test",
                "password", "StrongPass#2026",
                "role", User.ROLE_MANAGER);
        TestHttpExchange ex = invokePost(servlet, params);

        assertEquals(1, dao.inserted.size());
        assertEquals(User.ROLE_CUSTOMER, dao.inserted.get(0).getRole());
        assertEquals("/restaurants.jsp", ex.redirectedTo.get());
        User sessionUser = (User) ex.sessionAttributes.get("user");
        assertEquals(User.ROLE_CUSTOMER, sessionUser.getRole());
        assertEquals(AccessPolicy.Decision.FORBIDDEN, AccessPolicy.decide("/staff/home.jsp", sessionUser));
    }

    @Test
    void ignoresArbitraryClientSuppliedRoleParameter() throws Exception {
        RecordingUserDao dao = new RecordingUserDao();
        RegisterServlet servlet = new RegisterServlet(new AuthService(dao));

        Map<String, String> params = Map.of(
                "name", "Custom Role Attempt",
                "email", "custom@gatherseat.test",
                "password", "StrongPass#2026",
                "role", "SUPERADMIN");
        TestHttpExchange ex = invokePost(servlet, params);

        assertEquals(1, dao.inserted.size());
        assertEquals(User.ROLE_CUSTOMER, dao.inserted.get(0).getRole());
        assertEquals("/restaurants.jsp", ex.redirectedTo.get());
    }

    @Test
    void existingManagerAccountLoginAndPermissionsRemainIntact() throws Exception {
        RecordingUserDao dao = new RecordingUserDao();
        User manager = new User(3L, "Restaurant Manager", "manager@gatherseat.test", User.ROLE_MANAGER);
        manager.setPasswordHash(AuthService.hashPassword("GatherSeat#2026"));
        dao.seed(manager);

        AuthService auth = new AuthService(dao);
        Optional<User> loggedIn = auth.authenticate("manager@gatherseat.test", "GatherSeat#2026");

        assertTrue(loggedIn.isPresent());
        assertEquals(User.ROLE_MANAGER, loggedIn.get().getRole());
        assertEquals("/staff/home.jsp", loggedIn.get().getHomePath());
        assertEquals(AccessPolicy.Decision.ALLOW, AccessPolicy.decide("/staff/home.jsp", loggedIn.get()));
    }

    @Test
    void validationFailureForwardsToRegisterWithoutEchoingRole() throws Exception {
        RecordingUserDao dao = new RecordingUserDao();
        RegisterServlet servlet = new RegisterServlet(new AuthService(dao));

        Map<String, String> params = Map.of(
                "name", "Alice",
                "email", "not-an-email",
                "password", "StrongPass#2026",
                "role", User.ROLE_MANAGER);
        TestHttpExchange ex = invokePost(servlet, params);

        assertTrue(dao.inserted.isEmpty());
        assertEquals("/register.jsp", ex.forwardedTo.get());
        assertEquals("Enter a valid email address.", ex.requestAttributes.get("error"));
        assertNull(ex.requestAttributes.get("role"));
    }

    @Test
    void registrationLoginAndGroupInviteJspsUseExpectedMarkupAndPlaceholders() throws Exception {
        Path webapp = Path.of("src", "main", "webapp");
        String registerJsp = Files.readString(webapp.resolve("register.jsp"), StandardCharsets.UTF_8);
        String indexJsp = Files.readString(webapp.resolve("index.jsp"), StandardCharsets.UTF_8);
        String restaurantsJsp = Files.readString(webapp.resolve("restaurants.jsp"), StandardCharsets.UTF_8);

        assertFalse(registerJsp.contains("Run a restaurant"), "Manager option must be removed from register.jsp");
        assertFalse(registerJsp.contains("value=\"MANAGER\""), "MANAGER radio input must be removed from register.jsp");
        assertFalse(registerJsp.contains("role-cards"), "Role selector fieldset must be removed from register.jsp");
        assertFalse(registerJsp.contains("you@example.com"));
        assertTrue(registerJsp.contains("placeholder=\"Enter your email address\""));

        assertFalse(indexJsp.contains("you@example.com"));
        assertTrue(indexJsp.contains("placeholder=\"Enter your email address\""));

        assertFalse(restaurantsJsp.contains("friend@example.com"));
        assertTrue(restaurantsJsp.contains("placeholder=\"Enter friend's email address\""));
    }

    private static final class TestHttpExchange {
        final Map<String, Object> requestAttributes = new HashMap<>();
        final Map<String, Object> sessionAttributes = new HashMap<>();
        final AtomicReference<String> redirectedTo = new AtomicReference<>();
        final AtomicReference<String> forwardedTo = new AtomicReference<>();
    }

    private static TestHttpExchange invokePost(RegisterServlet servlet, Map<String, String> params) throws Exception {
        TestHttpExchange ex = new TestHttpExchange();

        HttpSession session = (HttpSession) Proxy.newProxyInstance(
                HttpSession.class.getClassLoader(),
                new Class<?>[]{HttpSession.class},
                (proxy, method, args) -> switch (method.getName()) {
                    case "setAttribute" -> {
                        ex.sessionAttributes.put((String) args[0], args[1]);
                        yield null;
                    }
                    case "getAttribute" -> ex.sessionAttributes.get(args[0]);
                    case "invalidate" -> {
                        ex.sessionAttributes.clear();
                        yield null;
                    }
                    default -> null;
                });

        HttpServletRequest req = (HttpServletRequest) Proxy.newProxyInstance(
                HttpServletRequest.class.getClassLoader(),
                new Class<?>[]{HttpServletRequest.class},
                (proxy, method, args) -> switch (method.getName()) {
                    case "getParameter" -> params.get(args[0]);
                    case "getContextPath" -> "";
                    case "getSession" -> session;
                    case "setAttribute" -> {
                        ex.requestAttributes.put((String) args[0], args[1]);
                        yield null;
                    }
                    case "getAttribute" -> ex.requestAttributes.get(args[0]);
                    case "getRequestDispatcher" -> {
                        String path = (String) args[0];
                        yield Proxy.newProxyInstance(
                                RequestDispatcher.class.getClassLoader(),
                                new Class<?>[]{RequestDispatcher.class},
                                (p, m, a) -> {
                                    if ("forward".equals(m.getName())) {
                                        ex.forwardedTo.set(path);
                                    }
                                    return null;
                                });
                    }
                    default -> null;
                });

        HttpServletResponse resp = (HttpServletResponse) Proxy.newProxyInstance(
                HttpServletResponse.class.getClassLoader(),
                new Class<?>[]{HttpServletResponse.class},
                (proxy, method, args) -> {
                    if ("sendRedirect".equals(method.getName())) {
                        ex.redirectedTo.set((String) args[0]);
                    }
                    return null;
                });

        servlet.doPost(req, resp);
        return ex;
    }
}
