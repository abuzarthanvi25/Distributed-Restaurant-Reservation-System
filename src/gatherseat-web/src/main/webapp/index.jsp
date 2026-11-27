<%@ page contentType="text/html;charset=UTF-8" %>
<%@ taglib prefix="c" uri="jakarta.tags.core" %>
<c:if test="${not empty sessionScope.user}">
    <c:redirect url="${sessionScope.user.homePath}"/>
</c:if>
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>Sign in - GatherSeat</title>
    <link rel="stylesheet" href="${pageContext.request.contextPath}/assets/css/gs.css">
</head>
<body class="auth-page">
<main class="auth-card card">
    <h1>GatherSeat</h1>
    <p class="muted">Sign in to manage your reservations.</p>

    <c:if test="${not empty error}">
        <p class="form-error" role="alert"><c:out value="${error}"/></p>
    </c:if>

    <form method="post" action="${pageContext.request.contextPath}/login">
        <input type="hidden" name="csrf" value="<c:out value='${sessionScope.csrfToken}'/>">

        <label for="email">Email</label>
        <input id="email" name="email" type="email" autocomplete="username" required autofocus
               value="<c:out value='${email}'/>">

        <label for="password">Password</label>
        <input id="password" name="password" type="password" autocomplete="current-password" required>

        <button type="submit" class="btn">Sign in</button>
    </form>

    <p class="auth-alt">No account? <a href="${pageContext.request.contextPath}/register.jsp">Create one</a></p>
</main>
</body>
</html>
