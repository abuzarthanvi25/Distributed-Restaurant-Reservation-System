package it.unipi.dsmt.gatherseatweb.model;

/** One in-app notification. createdAt is a UTC instant in ISO-8601 (ends in Z); link is a path inside the app, or null. */
public class Notification {

    private final long id;
    private final String type;
    private final String message;
    private final String link;
    private final String createdAt;
    private final boolean read;

    public Notification(long id, String type, String message, String link, String createdAt, boolean read) {
        this.id = id;
        this.type = type;
        this.message = message;
        this.link = link;
        this.createdAt = createdAt;
        this.read = read;
    }

    public long getId() {
        return id;
    }

    public String getType() {
        return type;
    }

    public String getMessage() {
        return message;
    }

    public String getLink() {
        return link;
    }

    public String getCreatedAt() {
        return createdAt;
    }

    public boolean isRead() {
        return read;
    }
}
