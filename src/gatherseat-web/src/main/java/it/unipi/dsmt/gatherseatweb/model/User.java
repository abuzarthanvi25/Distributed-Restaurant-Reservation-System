package it.unipi.dsmt.gatherseatweb.model;

public class User {

    public static final String ROLE_CUSTOMER = "CUSTOMER";
    public static final String ROLE_MANAGER = "MANAGER";

    private Long id;
    private String name;
    private String email;
    private String role;

    /** Never serialized to JSON and never stored in the session. */
    private transient String passwordHash;

    public User() {
    }

    public User(Long id, String name, String email, String role) {
        this.id = id;
        this.name = name;
        this.email = email;
        this.role = role;
    }

    public Long getId() {
        return id;
    }

    public String getName() {
        return name;
    }

    public String getEmail() {
        return email;
    }

    public String getRole() {
        return role;
    }

    public String getPasswordHash() {
        return passwordHash;
    }

    public void setId(Long id) {
        this.id = id;
    }

    public void setName(String name) {
        this.name = name;
    }

    public void setEmail(String email) {
        this.email = email;
    }

    public void setRole(String role) {
        this.role = role;
    }

    public void setPasswordHash(String passwordHash) {
        this.passwordHash = passwordHash;
    }

    /** Landing page after login, by role (also used from JSP as ${user.homePath}). */
    public String getHomePath() {
        return ROLE_MANAGER.equals(role) ? "/manager/home.jsp" : "/restaurants.jsp";
    }

    /** Copy without the password hash, safe to put in the session. */
    public User toSessionUser() {
        return new User(id, name, email, role);
    }
}
