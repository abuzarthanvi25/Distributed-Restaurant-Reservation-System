package it.unipi.dsmt.gatherseatweb.filter;

import jakarta.servlet.*;
import jakarta.servlet.annotation.WebFilter;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import jakarta.servlet.http.HttpSession;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.SecureRandom;
import java.util.Base64;
import java.util.Set;

/**
 * Makes sure every visitor has a session CSRF token (so login and register forms can carry one)
 * and rejects state-changing requests whose token is missing or wrong.
 * The token is read from the "csrf" form field or the "X-CSRF-Token" header.
 */
@WebFilter("/*")
public class CsrfFilter implements Filter {

    public static final String SESSION_ATTRIBUTE = "csrfToken";
    public static final String FORM_FIELD = "csrf";
    public static final String HEADER = "X-CSRF-Token";

    private static final Set<String> SAFE_METHODS = Set.of("GET", "HEAD", "OPTIONS");
    private static final SecureRandom RANDOM = new SecureRandom();

    public static String newToken() {
        byte[] bytes = new byte[32];
        RANDOM.nextBytes(bytes);
        return Base64.getUrlEncoder().withoutPadding().encodeToString(bytes);
    }

    @Override
    public void doFilter(ServletRequest request, ServletResponse response, FilterChain chain)
            throws IOException, ServletException {
        HttpServletRequest req = (HttpServletRequest) request;
        HttpServletResponse resp = (HttpServletResponse) response;

        if (req.getServletPath().startsWith("/assets/")) {
            chain.doFilter(request, response);
            return;
        }

        HttpSession session = req.getSession(true);
        String expected = (String) session.getAttribute(SESSION_ATTRIBUTE);
        if (expected == null) {
            expected = newToken();
            session.setAttribute(SESSION_ATTRIBUTE, expected);
        }

        if (!SAFE_METHODS.contains(req.getMethod())) {
            String supplied = req.getHeader(HEADER);
            if (supplied == null) {
                supplied = req.getParameter(FORM_FIELD);
            }
            if (supplied == null || !MessageDigest.isEqual(
                    supplied.getBytes(StandardCharsets.UTF_8),
                    expected.getBytes(StandardCharsets.UTF_8))) {
                resp.sendError(HttpServletResponse.SC_FORBIDDEN, "Invalid or missing CSRF token");
                return;
            }
        }
        chain.doFilter(request, response);
    }
}
