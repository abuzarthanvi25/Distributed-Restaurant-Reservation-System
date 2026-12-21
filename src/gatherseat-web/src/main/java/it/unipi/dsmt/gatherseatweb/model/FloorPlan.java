package it.unipi.dsmt.gatherseatweb.model;

import java.util.ArrayList;
import java.util.Comparator;
import java.util.List;

/**
 * One restaurant's floor for one dining slot and party size: its areas (main hall, terrace, ...) with every table
 * and what that table looks like to the signed-in customer. Display only and advisory, like availability: another
 * customer can take a free table before a booking command is processed.
 */
public class FloorPlan {

    public static final String FREE = "FREE";           // free, and seats the party
    public static final String TOO_SMALL = "TOO_SMALL"; // free, but fewer seats than guests
    public static final String TAKEN = "TAKEN";         // booked or held by someone else
    public static final String YOURS = "YOURS";         // held for the signed-in customer (booking or group)

    /** How wide a floor plan row may grow before tables wrap to the next row, in grid cells. */
    static final int ROW_WIDTH = 18;
    static final int GAP = 1;

    /** What one table looks like. The customer's own table comes first, then taken, then size. */
    public static String stateOf(boolean taken, boolean mine, int seats, int guests) {
        if (mine) {
            return YOURS;
        }
        if (taken) {
            return TAKEN;
        }
        return seats >= guests ? FREE : TOO_SMALL;
    }

    /** Shape to draw when the restaurant did not set one. */
    public static String defaultShape(int seats) {
        if (seats <= 2) {
            return "ROUND";
        }
        return seats <= 4 ? "SQUARE" : "RECTANGLE";
    }

    public static class Table {
        private final long id;
        private final int number;
        private final int seats;
        private final String shape;
        private final String placement;
        private int col;
        private int row;
        private int width;
        private int height;
        private final String state;

        public Table(long id, int number, int seats, String shape, String placement,
                     int col, int row, int width, int height, String state) {
            this.id = id;
            this.number = number;
            this.seats = seats;
            this.shape = shape != null ? shape : defaultShape(seats);
            this.placement = placement;
            this.col = col;
            this.row = row;
            this.width = width;
            this.height = height;
            this.state = state;
        }

        public long getId() { return id; }
        public int getNumber() { return number; }
        public int getSeats() { return seats; }
        public String getShape() { return shape; }
        public String getPlacement() { return placement; }
        public int getCol() { return col; }
        public int getRow() { return row; }
        public int getWidth() { return width; }
        public int getHeight() { return height; }
        public String getState() { return state; }

        boolean isPlaced() {
            return width > 0 && height > 0;
        }
    }

    public static class Area {
        private final long id;
        private final String name;
        private final String kind;
        private final List<Table> tables = new ArrayList<>();
        private int open;
        private int total;

        public Area(long id, String name, String kind) {
            this.id = id;
            this.name = name;
            this.kind = kind;
        }

        public long getId() { return id; }
        public String getName() { return name; }
        public String getKind() { return kind; }
        public List<Table> getTables() { return tables; }
        /** Tables that are free and seat the party. */
        public int getOpen() { return open; }
        public int getTotal() { return total; }
    }

    private final long restaurantId;
    private final String restaurantName;
    private final long slotId;
    private final String startsAt;
    private final String endsAt;
    private final int guests;
    private final List<Area> areas = new ArrayList<>();
    private Long suggestedTableId;

    public FloorPlan(long restaurantId, String restaurantName, long slotId, String startsAt, String endsAt, int guests) {
        this.restaurantId = restaurantId;
        this.restaurantName = restaurantName;
        this.slotId = slotId;
        this.startsAt = startsAt;
        this.endsAt = endsAt;
        this.guests = guests;
    }

    public long getRestaurantId() { return restaurantId; }
    public String getRestaurantName() { return restaurantName; }
    public long getSlotId() { return slotId; }
    public String getStartsAt() { return startsAt; }
    public String getEndsAt() { return endsAt; }
    public int getGuests() { return guests; }
    public List<Area> getAreas() { return areas; }
    /** The table the booking would get today ("best fit"), or null when none is free. */
    public Long getSuggestedTableId() { return suggestedTableId; }

    /** Counts open tables, places tables the restaurant has not laid out, and works out the best-fit table. */
    public void finish() {
        Table best = null;
        for (Area area : areas) {
            area.total = area.tables.size();
            area.open = (int) area.tables.stream().filter(t -> FREE.equals(t.state)).count();
            layOut(area.tables);
            for (Table t : area.tables) {
                if (FREE.equals(t.state) && (best == null || t.seats < best.seats
                        || (t.seats == best.seats && t.id < best.id))) {
                    best = t;
                }
            }
        }
        suggestedTableId = best == null ? null : best.id;
    }

    /** Size in grid cells for a table the restaurant gave no size for. */
    static int[] defaultSize(String shape, int seats) {
        if ("RECTANGLE".equals(shape)) {
            return new int[]{seats <= 4 ? 4 : seats <= 6 ? 5 : seats <= 8 ? 6 : 7, 2};
        }
        int side = seats <= 2 ? 2 : 3;
        return new int[]{side, side};
    }

    /**
     * Gives every table without a position a place: a left to right flow below the tables that already have
     * one, wrapping at {@value #ROW_WIDTH} cells. Tables keep their order by number.
     */
    static void layOut(List<Table> tables) {
        int startRow = 0;
        for (Table t : tables) {
            if (t.isPlaced()) {
                startRow = Math.max(startRow, t.row + t.height + GAP);
            }
        }
        int col = 0;
        int row = startRow;
        int rowHeight = 0;
        List<Table> loose = new ArrayList<>(tables);
        loose.removeIf(Table::isPlaced);
        loose.sort(Comparator.comparingInt(Table::getNumber));
        for (Table t : loose) {
            int[] size = defaultSize(t.shape, t.seats);
            if (col > 0 && col + size[0] > ROW_WIDTH) {
                col = 0;
                row += rowHeight + GAP;
                rowHeight = 0;
            }
            t.col = col;
            t.row = row;
            t.width = size[0];
            t.height = size[1];
            col += size[0] + GAP;
            rowHeight = Math.max(rowHeight, size[1]);
        }
    }
}
