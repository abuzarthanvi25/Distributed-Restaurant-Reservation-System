<%@ page contentType="text/html;charset=UTF-8" %>
<%@ taglib prefix="c" uri="jakarta.tags.core" %>
<c:if test="${not empty sessionScope.user}">
    <c:redirect url="${sessionScope.user.homePath}"/>
</c:if>
<!DOCTYPE html>
<html lang="en">
<head>
    <%@ include file="/WEB-INF/jspf/head-public.jspf" %>
    <title>Sign in - GatherSeat</title>
</head>
<body class="auth-page" data-ctx="${pageContext.request.contextPath}">
<%@ include file="/WEB-INF/jspf/icons.jspf" %>
<%@ include file="/WEB-INF/jspf/auth-aside.jspf" %>
<main class="auth-main" id="main">
    <div class="auth-card card">
        <a class="brand" href="${pageContext.request.contextPath}/index.jsp">
            <span class="brand-mark"><svg class="icon" aria-hidden="true"><use href="#i-logo"/></svg></span> GatherSeat
        </a>
        <div class="stack" style="gap:4px">
            <h1>Welcome back</h1>
            <p class="muted">Sign in to manage your reservations.</p>
        </div>

        <c:if test="${not empty error}">
            <p class="form-error" role="alert"><svg class="icon" aria-hidden="true"><use href="#i-alert"/></svg>
                <span><c:out value="${error}"/></span></p>
        </c:if>

        <form method="post" action="${pageContext.request.contextPath}/login" data-busy-form>
            <input type="hidden" name="csrf" value="<c:out value='${sessionScope.csrfToken}'/>">

            <div class="field">
                <label for="email">Email</label>
                <input id="email" name="email" type="email" autocomplete="username" required autofocus
                       placeholder="Enter your email address" value="<c:out value='${email}'/>">
            </div>

            <div class="field">
                <label for="password">Password</label>
                <div class="input-wrap">
                    <input id="password" name="password" type="password" autocomplete="current-password" required>
                    <button type="button" class="icon-btn input-end" data-toggle-password="password" aria-label="Show password">
                        <svg class="icon" aria-hidden="true"><use href="#i-eye"/></svg>
                    </button>
                </div>
            </div>

            <button type="submit" class="btn btn-block">Sign in</button>
        </form>

        <p class="auth-alt">New to GatherSeat? <a href="${pageContext.request.contextPath}/register.jsp">Create an account</a></p>
    </div>
</main>
<script src="${pageContext.request.contextPath}/assets/js/pages/auth.js?v=20261129b"></script>
</body>
</html>
