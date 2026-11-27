package it.unipi.dsmt.gatherseatweb;

import it.unipi.dsmt.gatherseatweb.db.Database;
import it.unipi.dsmt.gatherseatweb.messaging.CommandPublisher;

import jakarta.servlet.ServletContextEvent;
import jakarta.servlet.ServletContextListener;
import jakarta.servlet.annotation.WebListener;

/** Releases the connection pool and the RabbitMQ connection when the application stops. */
@WebListener
public class AppLifecycle implements ServletContextListener {

    @Override
    public void contextDestroyed(ServletContextEvent event) {
        CommandPublisher.getInstance().close();
        Database.close();
    }
}
