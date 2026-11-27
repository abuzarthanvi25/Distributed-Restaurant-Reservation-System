package it.unipi.dsmt.gatherseatweb.filter;

import com.google.gson.Gson;
import it.unipi.dsmt.gatherseatweb.dto.ApiResponse;
import it.unipi.dsmt.gatherseatweb.model.User;
import it.unipi.dsmt.gatherseatweb.security.AccessPolicy;

import jakarta.servlet.*;
import jakarta.servlet.annotation.WebFilter;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import jakarta.servlet.http.HttpSession;

import java.io.IOException;
import java.util.UUID;

/** Enforces {@link AccessPolicy}: login redirect (or 401 for APIs) and role checks (403). */
@WebFilter("/*")
public class AuthFilter implements Filter {

    private final Gson gson = new Gson();

    @Override
    public void doFilter(ServletRequest request, ServletResponse response, FilterChain chain)
            throws IOException, ServletException {
        HttpServletRequest req = (HttpServletRequest) request;
        HttpServletResponse resp = (HttpServletResponse) response;

        String path = req.getServletPath() + (req.getPathInfo() == null ? "" : req.getPathInfo());
        HttpSession session = req.getSession(false);
        User user = session == null ? null : (User) session.getAttribute("user");

        switch (AccessPolicy.decide(path, user)) {
            case ALLOW -> chain.doFilter(request, response);
            case UNAUTHENTICATED -> {
                if (AccessPolicy.isApi(path)) {
                    writeJson(resp, HttpServletResponse.SC_UNAUTHORIZED, "Please sign in.");
                } else {
                    resp.sendRedirect(req.getContextPath() + "/index.jsp");
                }
            }
            case FORBIDDEN -> {
                if (AccessPolicy.isApi(path)) {
                    writeJson(resp, HttpServletResponse.SC_FORBIDDEN, "You do not have access to this resource.");
                } else {
                    resp.sendError(HttpServletResponse.SC_FORBIDDEN, "You do not have access to this page.");
                }
            }
        }
    }

    private void writeJson(HttpServletResponse resp, int status, String message) throws IOException {
        resp.setStatus(status);
        resp.setContentType("application/json");
        resp.setCharacterEncoding("UTF-8");
        resp.getWriter().write(gson.toJson(ApiResponse.error(message, UUID.randomUUID().toString())));
    }
}
