<%@ page contentType="text/html;charset=UTF-8" language="java" %>

<!DOCTYPE html>
<html lang="en">
<head>
    <%@ include file="/WEB-INF/jspf/head.jspf" %>
    <title>Group booking – GatherSeat</title>
</head>

<body data-ctx="${pageContext.request.contextPath}"
      data-user-id="<c:out value='${sessionScope.user.id}'/>">

<%@ include file="/WEB-INF/jspf/nav.jspf" %>

<main class="container" id="main">
    <div class="page-header">
        <h1>Group booking</h1>
        <p id="group-lede">Friends respond, then the organizer confirms.</p>
    </div>

    <p id="group-notice" class="notice" role="status" aria-live="polite" hidden></p>
    <p id="group-status" class="muted" aria-live="polite" hidden></p>

    <div id="group-skeleton" class="group-page" aria-hidden="true">
        <div class="card skeleton" style="height:140px"></div>
        <div class="card skeleton" style="height:200px"></div>
    </div>

    <div id="group-page" class="group-page" hidden>
        <section class="card group-head" aria-labelledby="group-title">
            <div class="group-head-top">
                <h2 id="group-title"></h2>
                <span id="group-badge"></span>
            </div>
            <div id="group-details" class="booking-details"></div>
            <p id="group-timer" class="countdown" hidden>
                <svg class="icon" aria-hidden="true"><use href="#i-clock"/></svg>
                <span id="group-timer-text"></span>
            </p>
            <p id="group-explainer" class="next-step">
                <svg class="icon" aria-hidden="true"><use href="#i-info"/></svg>
                <span id="group-explainer-text"></span>
            </p>
            <div id="group-actions" class="group-actions"></div>
        </section>

        <section class="card group-head" aria-labelledby="members-title">
            <h2 id="members-title">People</h2>
            <ul id="group-members" class="members"></ul>
        </section>

        <p><a href="${pageContext.request.contextPath}/my-bookings.jsp">Back to My bookings</a></p>
    </div>

    <div id="group-missing" class="card empty" hidden>
        <span class="empty-icon"><svg class="icon" aria-hidden="true"><use href="#i-users"/></svg></span>
        <h2>Group not found</h2>
        <p>This group does not exist, or you are not part of it.</p>
        <a class="btn" href="${pageContext.request.contextPath}/my-bookings.jsp">My bookings</a>
    </div>
</main>

<%@ include file="/WEB-INF/jspf/footer.jspf" %>
<script defer src="${pageContext.request.contextPath}/assets/js/pages/group.js?v=20261201a"></script>
</body>
</html>
