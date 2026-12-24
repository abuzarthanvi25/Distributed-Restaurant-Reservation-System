package it.unipi.dsmt.gatherseatweb.servlet;

import it.unipi.dsmt.gatherseatweb.db.UserDao;
import it.unipi.dsmt.gatherseatweb.model.User;
import it.unipi.dsmt.gatherseatweb.service.AuthService;

import jakarta.servlet.ServletException;
import jakarta.servlet.annotation.WebServlet;
import jakarta.servlet.http.HttpServlet;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;

import java.io.IOException;
import java.sql.SQLException;

@WebServlet("/register")
public class RegisterServlet extends HttpServlet {

    private final AuthService auth;

    public RegisterServlet() {
        this(new AuthService(new UserDao()));
    }

    RegisterServlet(AuthService auth) {
        this.auth = auth;
    }

    @Override
    protected void doGet(HttpServletRequest req, HttpServletResponse resp) throws IOException {
        resp.sendRedirect(req.getContextPath() + "/register.jsp");
    }

    @Override
    protected void doPost(HttpServletRequest req, HttpServletResponse resp)
            throws IOException, ServletException {
        String name = req.getParameter("name");
        String email = req.getParameter("email");
        String password = req.getParameter("password");

        try {
            // Public self-registration always creates customer accounts; any client-supplied role is ignored.
            User user = auth.register(name, email, password, User.ROLE_CUSTOMER);
            LoginServlet.startSession(req, user);
            resp.sendRedirect(req.getContextPath() + user.getHomePath());
        } catch (AuthService.AuthException e) {
            fail(req, resp, e.getMessage(), name, email);
        } catch (SQLException | IllegalStateException e) {
            System.out.println("[gatherseat.auth]: registration failed: " + e.getMessage());
            resp.setStatus(HttpServletResponse.SC_SERVICE_UNAVAILABLE);
            fail(req, resp, "The service is temporarily unavailable. Please try again.", name, email);
        }
    }

    private void fail(HttpServletRequest req, HttpServletResponse resp, String message,
                      String name, String email) throws ServletException, IOException {
        req.setAttribute("error", message);
        req.setAttribute("name", name == null ? "" : name);
        req.setAttribute("email", email == null ? "" : email);
        req.getRequestDispatcher("/register.jsp").forward(req, resp);
    }
}
