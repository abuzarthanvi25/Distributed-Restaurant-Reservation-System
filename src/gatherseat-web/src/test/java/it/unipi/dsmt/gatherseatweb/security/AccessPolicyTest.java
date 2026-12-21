package it.unipi.dsmt.gatherseatweb.security;

import static it.unipi.dsmt.gatherseatweb.security.AccessPolicy.Decision.ALLOW;
import static it.unipi.dsmt.gatherseatweb.security.AccessPolicy.Decision.FORBIDDEN;
import static it.unipi.dsmt.gatherseatweb.security.AccessPolicy.Decision.UNAUTHENTICATED;
import static org.junit.jupiter.api.Assertions.assertEquals;

import it.unipi.dsmt.gatherseatweb.model.User;
import org.junit.jupiter.api.Test;

class AccessPolicyTest {

    private final User customer = new User(1L, "Customer", "c@example.test", User.ROLE_CUSTOMER);
    private final User manager = new User(2L, "Manager", "m@example.test", User.ROLE_MANAGER);

    @Test
    void publicPathsAreOpenToEveryone() {
        for (String path : new String[]{"/", "/index.jsp", "/register.jsp", "/login", "/register", "/api/health",
                "/assets/css/gs.css"}) {
            assertEquals(ALLOW, AccessPolicy.decide(path, null), path);
        }
    }

    @Test
    void anonymousVisitorsMustSignInEverywhereElse() {
        for (String path : new String[]{"/restaurants.jsp", "/api/availability", "/api/floor", "/api/bookings", "/staff/home.jsp",
                "/anything-else"}) {
            assertEquals(UNAUTHENTICATED, AccessPolicy.decide(path, null), path);
        }
    }

    @Test
    void customerPagesAndApisAreForCustomersOnly() {
        for (String path : new String[]{"/restaurants.jsp", "/my-bookings.jsp", "/api/restaurants",
                "/api/availability", "/api/floor", "/api/my-bookings", "/api/bookings", "/api/bookings/5/cancel",
                "/group.jsp", "/groups.jsp", "/api/groups", "/api/groups/9", "/api/groups/9/confirm"}) {
            assertEquals(ALLOW, AccessPolicy.decide(path, customer), path);
            assertEquals(FORBIDDEN, AccessPolicy.decide(path, manager), path);
        }
    }

    @Test
    void staffAreaIsForManagersOnly() {
        for (String path : new String[]{"/staff/home.jsp", "/staff", "/api/staff/x"}) {
            assertEquals(ALLOW, AccessPolicy.decide(path, manager), path);
            assertEquals(FORBIDDEN, AccessPolicy.decide(path, customer), path);
        }
    }

    @Test
    void notificationsAreForAnySignedInUser() {
        assertEquals(UNAUTHENTICATED, AccessPolicy.decide("/api/notifications", null));
        assertEquals(ALLOW, AccessPolicy.decide("/api/notifications", customer));
        assertEquals(ALLOW, AccessPolicy.decide("/api/notifications", manager));
    }

    @Test
    void pathCaseCannotBypassTheRules() {
        assertEquals(FORBIDDEN, AccessPolicy.decide("/STAFF/home.jsp", customer));
        assertEquals(FORBIDDEN, AccessPolicy.decide("/API/Availability", manager));
    }
}
