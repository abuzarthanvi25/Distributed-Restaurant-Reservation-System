package it.unipi.dsmt.gatherseatweb.websocket;

import it.unipi.dsmt.gatherseatweb.model.User;

import jakarta.servlet.http.HttpSession;
import jakarta.websocket.HandshakeResponse;
import jakarta.websocket.server.HandshakeRequest;
import jakarta.websocket.server.ServerEndpointConfig;

/**
 * Ties a WebSocket connection to the signed-in user of the HTTP session that opened it.
 *
 * The identity comes only from the server-side session. Nothing the browser sends (query string, message) is
 * trusted. The container hands each connection its own copy of the user properties, so connections cannot see
 * each other's entries. A connection without a signed-in session gets no user id and is closed by the endpoint.
 */
public class HttpSessionConfigurator extends ServerEndpointConfig.Configurator {

    static final String USER_ID = "gs.userId";
    static final String HTTP_SESSION = "gs.httpSession";

    @Override
    public void modifyHandshake(ServerEndpointConfig config, HandshakeRequest request, HandshakeResponse response) {
        HttpSession http = (HttpSession) request.getHttpSession();
        if (http == null) {
            return;
        }
        try {
            Object user = http.getAttribute("user");
            if (user instanceof User signedIn && signedIn.getId() != null) {
                config.getUserProperties().put(USER_ID, signedIn.getId());
                config.getUserProperties().put(HTTP_SESSION, http);
            }
        } catch (IllegalStateException expired) {
            // The session was invalidated while the handshake ran: treat as signed out.
        }
    }
}
