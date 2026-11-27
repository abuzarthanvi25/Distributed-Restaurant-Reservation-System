<%@ page contentType="text/html;charset=UTF-8" %>
<%@ taglib prefix="c" uri="jakarta.tags.core" %>
<c:if test="${not empty sessionScope.user}">
    <c:redirect url="${sessionScope.user.homePath}"/>
</c:if>
<c:set var="selectedRole" value="${empty role ? 'CUSTOMER' : role}"/>
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>Create account - GatherSeat</title>
    <link rel="stylesheet" href="${pageContext.request.contextPath}/assets/css/gs.css">
</head>
<body class="auth-page">
<main class="auth-card card">
    <h1>Create account</h1>
    <p class="muted">Join GatherSeat as a customer or a restaurant manager.</p>

    <c:if test="${not empty error}">
        <p class="form-error" role="alert"><c:out value="${error}"/></p>
    </c:if>

    <form method="post" action="${pageContext.request.contextPath}/register">
        <input type="hidden" name="csrf" value="<c:out value='${sessionScope.csrfToken}'/>">

        <label for="name">Name</label>
        <input id="name" name="name" type="text" maxlength="100" autocomplete="name" required autofocus
               value="<c:out value='${name}'/>">

        <label for="email">Email</label>
        <input id="email" name="email" type="email" maxlength="255" autocomplete="username" required
               value="<c:out value='${email}'/>">

        <label for="password">Password</label>
        <input id="password" name="password" type="password" minlength="8" autocomplete="new-password" required
               aria-describedby="password-hint">
        <small id="password-hint" class="muted">At least 8 characters.</small>

        <label for="role">Account type</label>
        <select id="role" name="role" required>
            <option value="CUSTOMER" ${selectedRole == 'CUSTOMER' ? 'selected' : ''}>Customer</option>
            <option value="MANAGER" ${selectedRole == 'MANAGER' ? 'selected' : ''}>Manager</option>
        </select>

        <button type="submit" class="btn">Create account</button>
    </form>

    <p class="auth-alt">Already registered? <a href="${pageContext.request.contextPath}/index.jsp">Sign in</a></p>
</main>
</body>
</html>
