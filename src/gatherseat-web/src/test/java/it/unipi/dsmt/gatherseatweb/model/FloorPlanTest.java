package it.unipi.dsmt.gatherseatweb.model;

import org.junit.jupiter.api.Test;

import java.util.ArrayList;
import java.util.List;

import static org.junit.jupiter.api.Assertions.*;

class FloorPlanTest {

    private static FloorPlan.Table table(long id, int number, int seats, String shape, int col, int row, int w, int h,
                                         String state) {
        return new FloorPlan.Table(id, number, seats, shape, "STANDARD", col, row, w, h, state);
    }

    @Test
    void stateOfPutsYoursFirstThenTakenThenSize() {
        assertEquals(FloorPlan.YOURS, FloorPlan.stateOf(true, true, 2, 6));
        assertEquals(FloorPlan.TAKEN, FloorPlan.stateOf(true, false, 6, 2));
        assertEquals(FloorPlan.TOO_SMALL, FloorPlan.stateOf(false, false, 2, 3));
        assertEquals(FloorPlan.FREE, FloorPlan.stateOf(false, false, 4, 4));
    }

    @Test
    void shapeDefaultsFromSeatsWhenTheRestaurantSetNone() {
        assertEquals("ROUND", table(1, 1, 2, null, 0, 0, 0, 0, "FREE").getShape());
        assertEquals("SQUARE", table(2, 2, 4, null, 0, 0, 0, 0, "FREE").getShape());
        assertEquals("RECTANGLE", table(3, 3, 8, null, 0, 0, 0, 0, "FREE").getShape());
        assertEquals("ROUND", table(4, 4, 8, "ROUND", 0, 0, 0, 0, "FREE").getShape());
    }

    @Test
    void finishCountsOpenTablesPerArea() {
        FloorPlan plan = new FloorPlan(1, "Pisa", 5, "2026-12-30T19:00", "2026-12-30T21:00", 3);
        FloorPlan.Area hall = new FloorPlan.Area(1, "Main Hall", "HALL");
        hall.getTables().add(table(1, 1, 2, null, 0, 0, 0, 0, FloorPlan.TOO_SMALL));
        hall.getTables().add(table(2, 2, 4, null, 0, 0, 0, 0, FloorPlan.FREE));
        hall.getTables().add(table(3, 3, 6, null, 0, 0, 0, 0, FloorPlan.TAKEN));
        plan.getAreas().add(hall);
        plan.finish();

        assertEquals(1, hall.getOpen());
        assertEquals(3, hall.getTotal());
    }

    @Test
    void suggestedTableIsTheSmallestFreeOneWithTheLowestIdOnATie() {
        FloorPlan plan = new FloorPlan(1, "Pisa", 5, "s", "e", 2);
        FloorPlan.Area hall = new FloorPlan.Area(1, "Main Hall", "HALL");
        FloorPlan.Area terrace = new FloorPlan.Area(2, "Terrace", "TERRACE");
        hall.getTables().add(table(10, 1, 6, null, 0, 0, 0, 0, FloorPlan.FREE));
        hall.getTables().add(table(11, 2, 4, null, 0, 0, 0, 0, FloorPlan.FREE));
        terrace.getTables().add(table(9, 3, 4, null, 0, 0, 0, 0, FloorPlan.FREE));
        terrace.getTables().add(table(8, 4, 2, null, 0, 0, 0, 0, FloorPlan.TAKEN));
        plan.getAreas().add(hall);
        plan.getAreas().add(terrace);
        plan.finish();

        assertEquals(9L, plan.getSuggestedTableId());
    }

    @Test
    void noSuggestionWhenNothingIsFree() {
        FloorPlan plan = new FloorPlan(1, "Pisa", 5, "s", "e", 2);
        FloorPlan.Area hall = new FloorPlan.Area(1, "Main Hall", "HALL");
        hall.getTables().add(table(1, 1, 4, null, 0, 0, 0, 0, FloorPlan.TAKEN));
        plan.getAreas().add(hall);
        plan.finish();

        assertNull(plan.getSuggestedTableId());
    }

    @Test
    void unplacedTablesFlowLeftToRightAndWrapWithoutOverlapping() {
        List<FloorPlan.Table> tables = new ArrayList<>();
        for (int i = 1; i <= 6; i++) {
            tables.add(table(i, i, 4, null, 0, 0, 0, 0, FloorPlan.FREE));   // 3x3 squares
        }
        FloorPlan.layOut(tables);

        for (FloorPlan.Table t : tables) {
            assertTrue(t.getWidth() > 0 && t.getHeight() > 0);
            assertTrue(t.getCol() + t.getWidth() <= FloorPlan.ROW_WIDTH, "stays inside the row width");
        }
        for (int a = 0; a < tables.size(); a++) {
            for (int b = a + 1; b < tables.size(); b++) {
                FloorPlan.Table x = tables.get(a);
                FloorPlan.Table y = tables.get(b);
                boolean apart = x.getCol() + x.getWidth() <= y.getCol() || y.getCol() + y.getWidth() <= x.getCol()
                        || x.getRow() + x.getHeight() <= y.getRow() || y.getRow() + y.getHeight() <= x.getRow();
                assertTrue(apart, "tables " + x.getNumber() + " and " + y.getNumber() + " overlap");
            }
        }
        assertEquals(0, tables.get(0).getRow());
        assertTrue(tables.get(5).getRow() > 0, "six 3-wide tables do not fit one row of 18");
    }

    @Test
    void laidOutTablesStayWhereTheyAreAndNewOnesGoBelow() {
        FloorPlan.Table placed = table(1, 1, 4, "SQUARE", 0, 0, 3, 3, FloorPlan.FREE);
        FloorPlan.Table loose = table(2, 2, 2, null, 0, 0, 0, 0, FloorPlan.FREE);
        FloorPlan.layOut(List.of(placed, loose));

        assertEquals(0, placed.getCol());
        assertEquals(0, placed.getRow());
        assertTrue(loose.getRow() >= 3 + FloorPlan.GAP);
    }
}
