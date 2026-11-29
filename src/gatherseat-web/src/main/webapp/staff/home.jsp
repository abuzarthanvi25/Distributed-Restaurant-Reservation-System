<%@ page contentType="text/html;charset=UTF-8" language="java" %>

<!DOCTYPE html>
<html lang="en">
<head>
    <%@ include file="/WEB-INF/jspf/head.jspf" %>
    <title>Manager dashboard – GatherSeat</title>
</head>

<body data-ctx="${pageContext.request.contextPath}"
      data-user-id="<c:out value='${sessionScope.user.id}'/>">

<%@ include file="/WEB-INF/jspf/nav.jspf" %>

<main class="container soon" id="main">
    <div class="page-header">
        <h1>Manager dashboard</h1>
        <p>Welcome, <c:out value="${sessionScope.user.name}"/>.</p>
    </div>

    <section class="card empty" aria-labelledby="soon-title">
        <span class="empty-icon"><svg class="icon" aria-hidden="true"><use href="#i-layout"/></svg></span>
        <h2 id="soon-title">Your dashboard is on its way</h2>
        <p>Restaurant tools are not available yet. Here is what will appear on this page.</p>
    </section>

    <div class="soon-grid">
        <section class="card">
            <svg class="icon" aria-hidden="true"><use href="#i-pin"/></svg>
            <h3>Restaurants and tables</h3>
            <p class="muted">Manage your venues, tables and their capacity.</p>
        </section>
        <section class="card">
            <svg class="icon" aria-hidden="true"><use href="#i-clock"/></svg>
            <h3>Dining slots</h3>
            <p class="muted">Open and close the time slots guests can book.</p>
        </section>
        <section class="card">
            <svg class="icon" aria-hidden="true"><use href="#i-list"/></svg>
            <h3>Reservations</h3>
            <p class="muted">See who is coming and when, in real time.</p>
        </section>
    </div>
</main>

<%@ include file="/WEB-INF/jspf/footer.jspf" %>
</body>
</html>
