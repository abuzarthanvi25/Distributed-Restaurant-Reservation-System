
<%@ page contentType="text/html;charset=UTF-8" language="java" %>

<!DOCTYPE html>
<html lang="en">
<head>
    <title>My bookings – GatherSeat</title>
    <%@ include file="/WEB-INF/jspf/head.jspf" %>
</head>

<body data-ctx="${pageContext.request.contextPath}"
      data-user-id="<c:out value='${sessionScope.user.id}'/>">

<%@ include file="/WEB-INF/jspf/nav.jspf" %>

<main class="container">
    <div class="page-header">
        <h1>My bookings</h1>
        <p class="muted">Your reservations. Only you can see them.</p>
    </div>

    <p id="bookings-notice" class="notice" role="status" aria-live="polite" hidden></p>
    <p id="bookings-status" class="muted" aria-live="polite"></p>
    <p id="bookings-empty" class="muted" hidden>
        You have no bookings yet. <a href="${pageContext.request.contextPath}/restaurants.jsp">Find a table</a>.
    </p>

    <div class="card table-wrap">
        <table id="bookings-table" class="data-table" hidden>
            <caption class="visually-hidden">Your reservations</caption>
            <thead>
            <tr>
                <th scope="col">Restaurant</th>
                <th scope="col">Date</th>
                <th scope="col">Time</th>
                <th scope="col">Guests</th>
                <th scope="col">Status</th>
                <th scope="col"><span class="visually-hidden">Actions</span></th>
            </tr>
            </thead>
            <tbody id="bookings-body"></tbody>
        </table>
    </div>
</main>

<script defer src="${pageContext.request.contextPath}/assets/js/pages/my-bookings.js"></script>
</body>
</html>
