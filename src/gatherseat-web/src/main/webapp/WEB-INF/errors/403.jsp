<%@ page contentType="text/html;charset=UTF-8" isErrorPage="true" %>
<%@ taglib prefix="c" uri="jakarta.tags.core" %>
<!DOCTYPE html>
<html lang="en">
<head>
    <%@ include file="/WEB-INF/jspf/head-public.jspf" %>
    <title>Access denied - GatherSeat</title>
</head>
<body class="error-page">
<main class="error-card card" id="main">
    <div class="error-code" aria-hidden="true">403</div>
    <h1>Access denied</h1>
    <p><c:out value="${empty requestScope['jakarta.servlet.error.message'] ? 'You do not have access to this page.' : requestScope['jakarta.servlet.error.message']}"/></p>
    <c:choose>
        <c:when test="${not empty sessionScope.user}">
            <a class="btn" href="${pageContext.request.contextPath}${sessionScope.user.homePath}">Go to my home page</a>
        </c:when>
        <c:otherwise>
            <a class="btn" href="${pageContext.request.contextPath}/index.jsp">Sign in</a>
        </c:otherwise>
    </c:choose>
</main>
</body>
</html>
