package it.unipi.dsmt.gatherseatweb.servlet;

import it.unipi.dsmt.gatherseatweb.db.UserDao;
import it.unipi.dsmt.gatherseatweb.filter.CsrfFilter;
import it.unipi.dsmt.gatherseatweb.model.User;
import it.unipi.dsmt.gatherseatweb.service.AuthService;

import jakarta.servlet.ServletException;
import jakarta.servlet.annotation.WebServlet;
import jakarta.servlet.http.HttpServlet;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import jakarta.servlet.http.HttpSession;

import java.io.IOException;
import java.sql.SQLException;
import java.util.Optional;

@WebServlet("/login")
public class LoginServlet extends HttpServlet {

    private final AuthService auth = new AuthService(new UserDao());

    @Override
    protected void doGet(HttpServletRequest req, HttpServletResponse resp) throws IOException {
        resp.sendRedirect(req.getContextPath() + "/index.jsp");
    }

    @Override
    protected void doPost(HttpServletRequest req, HttpServletResponse resp)
            throws IOException, ServletException {
        String email = req.getParameter("email");
        String password = req.getParameter("password");

        try {
            Optional<User> user = auth.authenticate(email, password);
            if (user.isEmpty()) {
                // Same message for unknown email and wrong password.
                fail(req, resp, "Invalid email or password.", email);
                return;
            }
            startSession(req, user.get());
            resp.sendRedirect(req.getContextPath() + homeFor(user.get()));
        } catch (SQLException | IllegalStateException e) {
            System.out.println("[gatherseat.auth]: login failed: " + e.getMessage());
            resp.setStatus(HttpServletResponse.SC_SERVICE_UNAVAILABLE);
            fail(req, resp, "The service is temporarily unavailable. Please try again.", email);
        }
    }

    /** Rotates the session id (against session fixation) and stores the user. */
    static void startSession(HttpServletRequest req, User user) {
        HttpSession session = req.getSession(true);
        req.changeSessionId();
        session.setAttribute("user", user);
        session.setAttribute(CsrfFilter.SESSION_ATTRIBUTE, CsrfFilter.newToken());
    }

    static String homeFor(User user) {
        return "/restaurants.jsp";
    }

    private void fail(HttpServletRequest req, HttpServletResponse resp, String message, String email)
            throws ServletException, IOException {
        req.setAttribute("error", message);
        req.setAttribute("email", email == null ? "" : email);
        req.getRequestDispatcher("/index.jsp").forward(req, resp);
    }
}
