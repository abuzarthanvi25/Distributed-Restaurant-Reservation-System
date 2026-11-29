<%@ page contentType="text/html;charset=UTF-8" isErrorPage="true" %>
<%@ taglib prefix="c" uri="jakarta.tags.core" %>
<!DOCTYPE html>
<html lang="en">
<head>
    <%@ include file="/WEB-INF/jspf/head-public.jspf" %>
    <title>Something went wrong - GatherSeat</title>
</head>
<body class="error-page">
<main class="error-card card" id="main">
    <div class="error-code" aria-hidden="true">500</div>
    <h1>Something went wrong</h1>
    <p>This is on our side. Please try again in a moment. Your bookings are safe.</p>
    <a class="btn" href="${pageContext.request.contextPath}/index.jsp">Back to GatherSeat</a>
</main>
</body>
</html>
