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

    private final AuthService auth = new AuthService(new UserDao());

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
        String role = req.getParameter("role");

        try {
            User user = auth.register(name, email, password, role);
            LoginServlet.startSession(req, user);
            resp.sendRedirect(req.getContextPath() + LoginServlet.homeFor(user));
        } catch (AuthService.AuthException e) {
            fail(req, resp, e.getMessage(), name, email, role);
        } catch (SQLException | IllegalStateException e) {
            System.out.println("[gatherseat.auth]: registration failed: " + e.getMessage());
            resp.setStatus(HttpServletResponse.SC_SERVICE_UNAVAILABLE);
            fail(req, resp, "The service is temporarily unavailable. Please try again.", name, email, role);
        }
    }

    private void fail(HttpServletRequest req, HttpServletResponse resp, String message,
                      String name, String email, String role) throws ServletException, IOException {
        req.setAttribute("error", message);
        req.setAttribute("name", name == null ? "" : name);
        req.setAttribute("email", email == null ? "" : email);
        req.setAttribute("role", role == null ? User.ROLE_CUSTOMER : role);
        req.getRequestDispatcher("/register.jsp").forward(req, resp);
    }
}
