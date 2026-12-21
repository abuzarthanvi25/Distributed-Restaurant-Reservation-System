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
    <p><a href="${pageContext.request.contextPath}/groups.jsp">&larr; My groups</a></p>

    <p id="group-notice" class="notice" role="status" aria-live="polite" hidden></p>
    <p id="group-status" class="muted" aria-live="polite" hidden></p>

    <div id="group-skeleton" class="stack" aria-hidden="true">
        <div class="card skeleton" style="height:140px"></div>
        <div class="card skeleton" style="height:200px"></div>
    </div>

    <div id="group-body" class="group-layout" hidden>
        <section class="card group-main" aria-labelledby="group-title">
            <div class="group-head">
                <div>
                    <h1 id="group-title"></h1>
                    <div id="group-details" class="booking-details"></div>
                    <div id="group-table" class="group-table" hidden>
                        <span id="group-table-text"></span>
                        <button type="button" id="group-table-open" class="btn btn-secondary btn-small" hidden>See the table</button>
                    </div>
                </div>
                <span id="group-badge"></span>
            </div>

            <div id="group-countdown" class="countdown" hidden>
                <svg class="icon" aria-hidden="true"><use href="#i-clock"/></svg>
                <span id="countdown-text"></span>
            </div>

            <h2 class="group-subtitle">Who is coming <span class="muted" id="group-progress"></span></h2>
            <ul id="group-members" class="members"></ul>
        </section>

        <aside class="card group-actions" aria-labelledby="actions-title">
            <h2 id="actions-title">Your part</h2>
            <p id="actions-hint" class="muted"></p>
            <div id="actions" class="stack" style="gap:8px"></div>
        </aside>
    </div>
</main>

<%@ include file="/WEB-INF/jspf/floor-dialog.jspf" %>
<%@ include file="/WEB-INF/jspf/footer.jspf" %>
<script defer src="${pageContext.request.contextPath}/assets/js/floor.js?v=20261221l"></script>
<script defer src="${pageContext.request.contextPath}/assets/js/pages/group.js?v=20261221l"></script>
</body>
</html>
