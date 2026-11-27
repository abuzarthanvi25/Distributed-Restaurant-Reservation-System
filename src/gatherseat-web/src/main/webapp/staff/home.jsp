<%@ page contentType="text/html;charset=UTF-8" language="java" %>

<!DOCTYPE html>
<html lang="en">
<head>
    <title>Manager dashboard – GatherSeat</title>
    <%@ include file="/WEB-INF/jspf/head.jspf" %>
</head>

<body data-ctx="${pageContext.request.contextPath}"
      data-user-id="<c:out value='${sessionScope.user.id}'/>">

<%@ include file="/WEB-INF/jspf/nav.jspf" %>

<main class="container">
    <div class="page-header">
        <h1>Manager dashboard</h1>
        <p class="muted">Welcome, <c:out value="${sessionScope.user.name}"/>.</p>
    </div>
    <section class="card">
        <h2>Coming soon</h2>
        <p class="muted">Restaurant, table, dining slot and reservation management will appear here.</p>
    </section>
</main>
</body>
</html>
