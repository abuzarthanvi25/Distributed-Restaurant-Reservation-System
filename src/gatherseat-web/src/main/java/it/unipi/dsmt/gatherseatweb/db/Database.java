package it.unipi.dsmt.gatherseatweb.db;

import com.zaxxer.hikari.HikariConfig;
import com.zaxxer.hikari.HikariDataSource;

import java.sql.Connection;
import java.sql.SQLException;
import java.sql.Statement;

/**
 * Lazily created MySQL connection pool. Configuration comes from environment variables:
 * GATHERSEAT_DB_URL (default jdbc:mysql://127.0.0.1:3307/gatherseat),
 * GATHERSEAT_DB_USER (default gatherseat) and GATHERSEAT_DB_PASSWORD (required).
 */
public final class Database {

    private static volatile HikariDataSource dataSource;

    private Database() {
    }

    public static Connection getConnection() throws SQLException {
        return pool().getConnection();
    }

    /** Returns true if the database answers a trivial query. */
    public static boolean isUp() {
        try (Connection c = getConnection(); Statement s = c.createStatement()) {
            s.execute("SELECT 1");
            return true;
        } catch (Exception e) {
            System.out.println("[gatherseat.db]: health check failed: " + e.getMessage());
            return false;
        }
    }

    public static void close() {
        HikariDataSource ds = dataSource;
        if (ds != null) {
            ds.close();
            dataSource = null;
        }
    }

    private static HikariDataSource pool() {
        HikariDataSource ds = dataSource;
        if (ds == null) {
            synchronized (Database.class) {
                ds = dataSource;
                if (ds == null) {
                    ds = create();
                    dataSource = ds;
                }
            }
        }
        return ds;
    }

    private static HikariDataSource create() {
        String password = System.getenv("GATHERSEAT_DB_PASSWORD");
        if (password == null || password.isEmpty()) {
            throw new IllegalStateException("GATHERSEAT_DB_PASSWORD is not set");
        }
        HikariConfig cfg = new HikariConfig();
        // Explicit class: DriverManager does not see drivers inside a Tomcat webapp classloader.
        cfg.setDriverClassName("com.mysql.cj.jdbc.Driver");
        cfg.setJdbcUrl(env("GATHERSEAT_DB_URL", "jdbc:mysql://127.0.0.1:3307/gatherseat"));
        cfg.setUsername(env("GATHERSEAT_DB_USER", "gatherseat"));
        cfg.setPassword(password);
        cfg.setMaximumPoolSize(10);
        cfg.setConnectionTimeout(3000); // fail fast, so /api/health answers quickly when MySQL is down
        cfg.setPoolName("gatherseat-pool");
        return new HikariDataSource(cfg);
    }

    private static String env(String name, String fallback) {
        String v = System.getenv(name);
        return (v == null || v.isEmpty()) ? fallback : v;
    }
}
