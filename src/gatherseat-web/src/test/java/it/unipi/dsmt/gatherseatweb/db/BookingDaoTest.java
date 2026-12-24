package it.unipi.dsmt.gatherseatweb.db;

import it.unipi.dsmt.gatherseatweb.model.Booking;
import org.junit.jupiter.api.Test;

import java.lang.reflect.Proxy;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.time.LocalDateTime;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.Set;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertTrue;

class BookingDaoTest {

    private record ReservationRow(long id, long customerId, String status, int guests,
                                  long restaurantId, String restaurantName, String city,
                                  long slotId, LocalDateTime startsAt, LocalDateTime endsAt,
                                  long tableId, int tableNumber, int tableSeats,
                                  String tableArea, String tablePlacement) {}

    private record GroupRow(long id, long organizerId, String organizerName, String status, Long reservationId) {}

    private record GroupMemberRow(long groupId, long userId, String response) {}

    /**
     * In-memory relational dataset backing fake JDBC statements for BookingDao.FIND_BY_CUSTOMER
     * and BookingDao.FIND_OWNED using the exact same SQL predicates as BookingDao.
     */
    private static final class InMemoryBookingStore {
        final List<ReservationRow> reservations = new ArrayList<>();
        final List<GroupRow> groups = new ArrayList<>();
        final List<GroupMemberRow> members = new ArrayList<>();

        BookingDao createDao() {
            return new BookingDao(() -> connection());
        }

        private Connection connection() {
            return (Connection) Proxy.newProxyInstance(
                    Connection.class.getClassLoader(),
                    new Class<?>[]{Connection.class},
                    (proxy, method, args) -> switch (method.getName()) {
                        case "prepareStatement" -> prepareStatement((String) args[0]);
                        case "close" -> null;
                        default -> throw new UnsupportedOperationException(method.getName());
                    });
        }

        private PreparedStatement prepareStatement(String sql) {
            Map<Integer, Long> longParams = new HashMap<>();
            return (PreparedStatement) Proxy.newProxyInstance(
                    PreparedStatement.class.getClassLoader(),
                    new Class<?>[]{PreparedStatement.class},
                    (proxy, method, args) -> switch (method.getName()) {
                        case "setLong" -> {
                            longParams.put((Integer) args[0], (Long) args[1]);
                            yield null;
                        }
                        case "executeQuery" -> executeQuery(sql, longParams);
                        case "close" -> null;
                        default -> throw new UnsupportedOperationException(method.getName());
                    });
        }

        private ResultSet executeQuery(String sql, Map<Integer, Long> params) {
            List<Map<String, Object>> rows = new ArrayList<>();
            if (BookingDao.FIND_BY_CUSTOMER.equals(sql)) {
                long ownedParam = params.get(1);
                long customerParam = params.get(2);
                long memberParam = params.get(3);
                assertEquals(ownedParam, customerParam);
                assertEquals(customerParam, memberParam);

                reservations.stream()
                        .sorted(Comparator.comparing(ReservationRow::startsAt).reversed()
                                .thenComparing(Comparator.comparingLong(ReservationRow::id).reversed()))
                        .forEach(r -> {
                            GroupRow g = findGroupByReservation(r.id());
                            boolean owned = r.customerId() == customerParam;
                            boolean acceptedShared = Booking.STATUS_CONFIRMED.equals(r.status())
                                    && g != null
                                    && "CONFIRMED".equals(g.status())
                                    && isAcceptedMember(g.id(), memberParam);
                            if (owned || acceptedShared) {
                                rows.add(toRowMap(r, g, owned));
                            }
                        });
            } else if (BookingDao.FIND_OWNED.equals(sql)) {
                long ownedParam = params.get(1);
                long customerParam = params.get(2);
                long reservationId = params.get(3);
                assertEquals(ownedParam, customerParam);

                reservations.stream()
                        .filter(r -> r.customerId() == customerParam && r.id() == reservationId)
                        .findFirst()
                        .ifPresent(r -> rows.add(toRowMap(r, findGroupByReservation(r.id()), true)));
            } else {
                throw new AssertionError("Unexpected SQL: " + sql);
            }
            return resultSet(rows);
        }

        private GroupRow findGroupByReservation(long reservationId) {
            return groups.stream()
                    .filter(g -> g.reservationId() != null && g.reservationId() == reservationId)
                    .findFirst()
                    .orElse(null);
        }

        private boolean isAcceptedMember(long groupId, long userId) {
            return members.stream().anyMatch(m ->
                    m.groupId() == groupId && m.userId() == userId && "ACCEPTED".equals(m.response()));
        }

        private static Map<String, Object> toRowMap(ReservationRow r, GroupRow g, boolean owned) {
            Map<String, Object> m = new HashMap<>();
            m.put("id", r.id());
            m.put("status", r.status());
            m.put("guests", r.guests());
            m.put("restaurant_id", r.restaurantId());
            m.put("restaurant_name", r.restaurantName());
            m.put("city", r.city());
            m.put("slot_id", r.slotId());
            m.put("starts_at", r.startsAt());
            m.put("ends_at", r.endsAt());
            m.put("table_id", r.tableId());
            m.put("table_number", r.tableNumber());
            m.put("table_seats", r.tableSeats());
            m.put("table_area", r.tableArea());
            m.put("table_placement", r.tablePlacement());
            m.put("group_id", g == null ? null : g.id());
            m.put("organizer_name", g == null ? null : g.organizerName());
            m.put("is_owned", owned);
            return m;
        }

        private static ResultSet resultSet(List<Map<String, Object>> rows) {
            final int[] index = {-1};
            final boolean[] lastWasNull = {false};
            return (ResultSet) Proxy.newProxyInstance(
                    ResultSet.class.getClassLoader(),
                    new Class<?>[]{ResultSet.class},
                    (proxy, method, args) -> switch (method.getName()) {
                        case "next" -> {
                            index[0]++;
                            yield index[0] < rows.size();
                        }
                        case "getLong" -> {
                            Object val = rows.get(index[0]).get(args[0]);
                            lastWasNull[0] = (val == null);
                            yield val == null ? 0L : ((Number) val).longValue();
                        }
                        case "getInt" -> {
                            Object val = rows.get(index[0]).get(args[0]);
                            lastWasNull[0] = (val == null);
                            yield val == null ? 0 : ((Number) val).intValue();
                        }
                        case "getString" -> {
                            Object val = rows.get(index[0]).get(args[0]);
                            lastWasNull[0] = (val == null);
                            yield (String) val;
                        }
                        case "getBoolean" -> {
                            Object val = rows.get(index[0]).get(args[0]);
                            lastWasNull[0] = (val == null);
                            yield Boolean.TRUE.equals(val);
                        }
                        case "getObject" -> {
                            Object val = rows.get(index[0]).get(args[0]);
                            lastWasNull[0] = (val == null);
                            yield val;
                        }
                        case "wasNull" -> lastWasNull[0];
                        case "close" -> null;
                        default -> throw new UnsupportedOperationException(method.getName());
                    });
        }
    }

    private static InMemoryBookingStore sampleStore() {
        InMemoryBookingStore store = new InMemoryBookingStore();
        LocalDateTime day1 = LocalDateTime.of(2027, 1, 10, 19, 0);
        LocalDateTime day2 = LocalDateTime.of(2027, 1, 11, 19, 0);
        LocalDateTime day3 = LocalDateTime.of(2027, 1, 12, 19, 0);
        LocalDateTime day4 = LocalDateTime.of(2027, 1, 13, 19, 0);

        // User IDs: 1 = Alice (organizer), 2 = Bob (accepted), 3 = Carol (declined), 4 = Dave (invited), 5 = Eve (unrelated)
        store.reservations.add(new ReservationRow(
                10L, 1L, Booking.STATUS_CONFIRMED, 2, 1L, "GatherSeat Pisa", "Pisa",
                100L, day1, day1.plusHours(2), 1L, 1, 2, "Main Hall", "WINDOW"));
        store.reservations.add(new ReservationRow(
                11L, 1L, Booking.STATUS_CANCELLED, 2, 1L, "GatherSeat Pisa", "Pisa",
                101L, day2, day2.plusHours(2), 1L, 1, 2, "Main Hall", "WINDOW"));
        // Confirmed group booking (reservation 20, owned by Alice, shared with accepted member Bob)
        store.reservations.add(new ReservationRow(
                20L, 1L, Booking.STATUS_CONFIRMED, 3, 2L, "GatherSeat London", "London",
                102L, day3, day3.plusHours(2), 3L, 1, 4, "Patio", "BOOTH"));
        // Cancelled group booking (reservation 21, previously confirmed then cancelled by Alice)
        store.reservations.add(new ReservationRow(
                21L, 1L, Booking.STATUS_CANCELLED, 2, 2L, "GatherSeat London", "London",
                103L, day4, day4.plusHours(2), 3L, 1, 4, "Patio", "BOOTH"));

        store.groups.add(new GroupRow(500L, 1L, "Alice", "CONFIRMED", 20L));
        store.groups.add(new GroupRow(501L, 1L, "Alice", "PENDING", null));
        store.groups.add(new GroupRow(502L, 1L, "Alice", "CANCELLED", 21L));

        // Organizer is also recorded as ACCEPTED in group_member (matches group_create SQL)
        store.members.add(new GroupMemberRow(500L, 1L, "ACCEPTED"));
        store.members.add(new GroupMemberRow(500L, 2L, "ACCEPTED"));
        store.members.add(new GroupMemberRow(500L, 3L, "DECLINED"));
        store.members.add(new GroupMemberRow(500L, 4L, "INVITED"));
        // Bob also accepted pending group 501 and cancelled group 502
        store.members.add(new GroupMemberRow(501L, 1L, "ACCEPTED"));
        store.members.add(new GroupMemberRow(501L, 2L, "ACCEPTED"));
        store.members.add(new GroupMemberRow(502L, 1L, "ACCEPTED"));
        store.members.add(new GroupMemberRow(502L, 2L, "ACCEPTED"));

        return store;
    }

    @Test
    void sqlQueriesEnforceSharedVisibilityDuplicateSafetyAndOwnerOnlyLookup() {
        String findSql = BookingDao.FIND_BY_CUSTOMER;
        assertTrue(findSql.contains("LEFT JOIN group_booking g ON g.reservation_id = r.id"));
        assertTrue(findSql.contains("(r.customer_id = ?) AS is_owned"));
        assertTrue(findSql.contains("r.status = 'CONFIRMED'"));
        assertTrue(findSql.contains("g.status = 'CONFIRMED'"));
        assertTrue(findSql.contains("EXISTS ("));
        assertTrue(findSql.contains("gm.response = 'ACCEPTED'"));

        String ownedSql = BookingDao.FIND_OWNED;
        assertTrue(ownedSql.contains("WHERE r.customer_id = ? AND r.id = ?"));
        assertFalse(ownedSql.contains("group_member"), "findOwned must stay strictly owner-only");
    }

    @Test
    void organizerSeesOwnAndGroupReservationsOnceWithoutDuplicates() throws Exception {
        BookingDao dao = sampleStore().createDao();

        List<Booking> aliceBookings = dao.findByCustomer(1L);
        assertEquals(4, aliceBookings.size());

        Set<Long> uniqueIds = new HashSet<>();
        for (Booking b : aliceBookings) {
            assertTrue(uniqueIds.add(b.getId()), "Duplicate reservation returned for organizer: " + b.getId());
            assertTrue(b.isOwned());
            assertFalse(b.isShared());
        }

        Booking groupRes = aliceBookings.stream().filter(b -> b.getId() == 20L).findFirst().orElseThrow();
        assertTrue(groupRes.isOwned());
        assertFalse(groupRes.isShared());
        assertTrue(groupRes.isCanCancel());
        assertEquals(500L, groupRes.getGroupId());
        assertEquals("Alice", groupRes.getOrganizerName());

        Booking ordinary = aliceBookings.stream().filter(b -> b.getId() == 10L).findFirst().orElseThrow();
        assertNull(ordinary.getGroupId());
        assertNull(ordinary.getOrganizerName());
        assertTrue(ordinary.isCanCancel());
    }

    @Test
    void acceptedInvitedMemberSeesConfirmedGroupBookingAsSharedAndNonCancellable() throws Exception {
        BookingDao dao = sampleStore().createDao();

        List<Booking> bobBookings = dao.findByCustomer(2L);
        assertEquals(1, bobBookings.size());

        Booking shared = bobBookings.get(0);
        assertEquals(20L, shared.getId());
        assertEquals(Booking.STATUS_CONFIRMED, shared.getStatus());
        assertFalse(shared.isOwned());
        assertTrue(shared.isShared());
        assertFalse(shared.isCanCancel());
        assertEquals(500L, shared.getGroupId());
        assertEquals("Alice", shared.getOrganizerName());
    }

    @Test
    void declinedInvitedAndUnrelatedUsersDoNotSeeConfirmedGroupBooking() throws Exception {
        BookingDao dao = sampleStore().createDao();

        assertTrue(dao.findByCustomer(3L).isEmpty(), "Declined member must not see group reservation");
        assertTrue(dao.findByCustomer(4L).isEmpty(), "Pending/invited member must not see group reservation");
        assertTrue(dao.findByCustomer(5L).isEmpty(), "Unrelated user must not see group reservation");
    }

    @Test
    void findOwnedAllowsOnlyReservationOwnerAndDeniesSharedMembers() throws Exception {
        BookingDao dao = sampleStore().createDao();

        Optional<Booking> ownerLookup = dao.findOwned(1L, 20L);
        assertTrue(ownerLookup.isPresent());
        assertTrue(ownerLookup.get().isOwned());
        assertTrue(ownerLookup.get().isCanCancel());

        assertTrue(dao.findOwned(2L, 20L).isEmpty(), "Accepted invited member must not pass findOwned");
        assertTrue(dao.findOwned(3L, 20L).isEmpty(), "Declined member must not pass findOwned");
        assertTrue(dao.findOwned(5L, 20L).isEmpty(), "Unrelated user must not pass findOwned");
    }
}
