<%@ page contentType="text/html;charset=UTF-8" isErrorPage="true" %>
<%@ taglib prefix="c" uri="jakarta.tags.core" %>
<!DOCTYPE html>
<html lang="en">
<head>
    <%@ include file="/WEB-INF/jspf/head-public.jspf" %>
    <title>Page not found - GatherSeat</title>
</head>
<body class="error-page">
<main class="error-card card" id="main">
    <div class="error-code" aria-hidden="true">404</div>
    <h1>We could not find that page</h1>
    <p>The page may have moved, or the address may be mistyped.</p>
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
