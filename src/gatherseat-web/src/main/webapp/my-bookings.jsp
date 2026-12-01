<%@ page contentType="text/html;charset=UTF-8" language="java" %>

<!DOCTYPE html>
<html lang="en">
<head>
    <%@ include file="/WEB-INF/jspf/head.jspf" %>
    <title>My bookings – GatherSeat</title>
</head>

<body data-ctx="${pageContext.request.contextPath}"
      data-user-id="<c:out value='${sessionScope.user.id}'/>">

<%@ include file="/WEB-INF/jspf/nav.jspf" %>

<main class="container" id="main">
    <div class="page-header">
        <h1>My bookings</h1>
        <p>Your reservations. Only you can see them.</p>
    </div>

    <p id="bookings-notice" class="notice" role="status" aria-live="polite" hidden></p>
    <p id="bookings-status" class="muted" aria-live="polite" hidden></p>

    <section id="groups-section" class="stack" style="margin-bottom:var(--s6)" aria-labelledby="groups-title" hidden>
        <h2 id="groups-title">Group bookings</h2>
        <ul id="groups-list" class="booking-list"></ul>
    </section>

    <div class="tabs" role="tablist" aria-label="Booking filter">
        <button type="button" role="tab" id="tab-upcoming" class="tab" aria-selected="true" aria-controls="bookings-list" data-tab="upcoming">
            Upcoming <span class="count" id="count-upcoming">0</span>
        </button>
        <button type="button" role="tab" id="tab-past" class="tab" aria-selected="false" aria-controls="bookings-list" data-tab="past" tabindex="-1">
            Past &amp; cancelled <span class="count" id="count-past">0</span>
        </button>
    </div>

    <div id="bookings-skeleton" class="booking-list" aria-hidden="true">
        <div class="card skeleton" style="height:96px"></div>
        <div class="card skeleton" style="height:96px"></div>
    </div>

    <ul id="bookings-list" class="booking-list" role="tabpanel" aria-labelledby="tab-upcoming" hidden></ul>

    <div id="bookings-empty" class="card empty" hidden>
        <span class="empty-icon"><svg class="icon" aria-hidden="true"><use href="#i-calendar"/></svg></span>
        <h2 id="empty-title">No upcoming bookings</h2>
        <p id="empty-text">Find a table and it will show up here.</p>
        <a class="btn" href="${pageContext.request.contextPath}/restaurants.jsp">Find a table</a>
    </div>
</main>

<%@ include file="/WEB-INF/jspf/footer.jspf" %>
<script defer src="${pageContext.request.contextPath}/assets/js/pages/my-bookings.js?v=20261201a"></script>
</body>
</html>
