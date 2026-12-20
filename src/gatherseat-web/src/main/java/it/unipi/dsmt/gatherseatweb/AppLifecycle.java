package it.unipi.dsmt.gatherseatweb;

import it.unipi.dsmt.gatherseatweb.db.Database;
import it.unipi.dsmt.gatherseatweb.messaging.CommandPublisher;
import it.unipi.dsmt.gatherseatweb.messaging.GroupEventConsumer;

import jakarta.servlet.ServletContextEvent;
import jakarta.servlet.ServletContextListener;
import jakarta.servlet.annotation.WebListener;

/** Starts the group event listener, and releases the connection pool and RabbitMQ connections on stop. */
@WebListener
public class AppLifecycle implements ServletContextListener {

    @Override
    public void contextInitialized(ServletContextEvent event) {
        GroupEventConsumer.getInstance().start();
    }

    @Override
    public void contextDestroyed(ServletContextEvent event) {
        GroupEventConsumer.getInstance().stop();
        CommandPublisher.getInstance().close();
        Database.close();
    }
}
