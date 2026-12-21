<%@ page contentType="text/html;charset=UTF-8" language="java" %>

<!DOCTYPE html>
<html lang="en">
<head>
    <%@ include file="/WEB-INF/jspf/head.jspf" %>
    <title>My groups – GatherSeat</title>
</head>

<body data-ctx="${pageContext.request.contextPath}"
      data-user-id="<c:out value='${sessionScope.user.id}'/>">

<%@ include file="/WEB-INF/jspf/nav.jspf" %>

<main class="container" id="main">
    <div class="page-header">
        <h1>My groups</h1>
        <p>Tables you are holding for friends, and invitations to answer.</p>
    </div>

    <p id="groups-status" class="muted" aria-live="polite" hidden></p>

    <div class="tabs" role="tablist" aria-label="Group filter">
        <button type="button" role="tab" id="tab-open" class="tab" aria-selected="true" aria-controls="groups-list" data-tab="open">
            Open <span class="count" id="count-open">0</span>
        </button>
        <button type="button" role="tab" id="tab-closed" class="tab" aria-selected="false" aria-controls="groups-list" data-tab="closed" tabindex="-1">
            Confirmed &amp; closed <span class="count" id="count-closed">0</span>
        </button>
    </div>

    <div id="groups-skeleton" class="booking-list" aria-hidden="true">
        <div class="card skeleton" style="height:96px"></div>
        <div class="card skeleton" style="height:96px"></div>
    </div>

    <ul id="groups-list" class="booking-list" role="tabpanel" aria-labelledby="tab-open" hidden></ul>

    <div id="groups-empty" class="card empty" hidden>
        <span class="empty-icon"><svg class="icon" aria-hidden="true"><use href="#i-users"/></svg></span>
        <h2 id="empty-title">No open groups</h2>
        <p id="empty-text">Pick a time, choose "Book for a group" and invite your friends by email.</p>
        <a class="btn" href="${pageContext.request.contextPath}/restaurants.jsp">Find a table</a>
    </div>
</main>

<%@ include file="/WEB-INF/jspf/footer.jspf" %>
<script defer src="${pageContext.request.contextPath}/assets/js/floor.js?v=20261221n"></script>
<script defer src="${pageContext.request.contextPath}/assets/js/pages/groups.js?v=20261221n"></script>
</body>
</html>
