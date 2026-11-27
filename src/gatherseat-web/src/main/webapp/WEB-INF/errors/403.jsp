<%@ page contentType="text/html;charset=UTF-8" isErrorPage="true" %>
<%@ taglib prefix="c" uri="jakarta.tags.core" %>
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>Access denied - GatherSeat</title>
    <link rel="stylesheet" href="${pageContext.request.contextPath}/assets/css/gs.css">
</head>
<body class="auth-page">
<main class="auth-card card">
    <h1>Access denied</h1>
    <p class="muted"><c:out value="${empty requestScope['jakarta.servlet.error.message'] ? 'You do not have access to this page.' : requestScope['jakarta.servlet.error.message']}"/></p>
    <c:choose>
        <c:when test="${not empty sessionScope.user}">
            <p class="auth-alt"><a href="${pageContext.request.contextPath}${sessionScope.user.homePath}">Back to my home page</a></p>
        </c:when>
        <c:otherwise>
            <p class="auth-alt"><a href="${pageContext.request.contextPath}/index.jsp">Sign in</a></p>
        </c:otherwise>
    </c:choose>
</main>
</body>
</html>
