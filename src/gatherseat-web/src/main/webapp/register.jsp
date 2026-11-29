<%@ page contentType="text/html;charset=UTF-8" %>
<%@ taglib prefix="c" uri="jakarta.tags.core" %>
<c:if test="${not empty sessionScope.user}">
    <c:redirect url="${sessionScope.user.homePath}"/>
</c:if>
<c:set var="selectedRole" value="${empty role ? 'CUSTOMER' : role}"/>
<!DOCTYPE html>
<html lang="en">
<head>
    <%@ include file="/WEB-INF/jspf/head-public.jspf" %>
    <title>Create account - GatherSeat</title>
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
            <h1>Create your account</h1>
            <p class="muted">It takes less than a minute.</p>
        </div>

        <c:if test="${not empty error}">
            <p class="form-error" role="alert"><svg class="icon" aria-hidden="true"><use href="#i-alert"/></svg>
                <span><c:out value="${error}"/></span></p>
        </c:if>

        <form method="post" action="${pageContext.request.contextPath}/register" data-busy-form>
            <input type="hidden" name="csrf" value="<c:out value='${sessionScope.csrfToken}'/>">

            <div class="field">
                <label for="name">Full name</label>
                <input id="name" name="name" type="text" maxlength="100" autocomplete="name" required autofocus
                       value="<c:out value='${name}'/>">
            </div>

            <div class="field">
                <label for="email">Email</label>
                <input id="email" name="email" type="email" maxlength="255" autocomplete="username" required
                       placeholder="you@example.com" value="<c:out value='${email}'/>">
            </div>

            <div class="field">
                <label for="password">Password</label>
                <div class="input-wrap">
                    <input id="password" name="password" type="password" minlength="8" autocomplete="new-password" required
                           aria-describedby="password-hint">
                    <button type="button" class="icon-btn input-end" data-toggle-password="password" aria-label="Show password">
                        <svg class="icon" aria-hidden="true"><use href="#i-eye"/></svg>
                    </button>
                </div>
                <small id="password-hint" class="hint">At least 8 characters.</small>
            </div>

            <fieldset class="role-cards">
                <legend>I want to</legend>
                <label class="role-card">
                    <input type="radio" name="role" value="CUSTOMER" ${selectedRole == 'CUSTOMER' ? 'checked' : ''} required>
                    <strong>Book tables</strong>
                    <span>Customer account</span>
                </label>
                <label class="role-card">
                    <input type="radio" name="role" value="MANAGER" ${selectedRole == 'MANAGER' ? 'checked' : ''}>
                    <strong>Run a restaurant</strong>
                    <span>Manager account</span>
                </label>
            </fieldset>

            <button type="submit" class="btn btn-block">Create account</button>
        </form>

        <p class="auth-alt">Already registered? <a href="${pageContext.request.contextPath}/index.jsp">Sign in</a></p>
    </div>
</main>
<script src="${pageContext.request.contextPath}/assets/js/pages/auth.js?v=20261129b"></script>
</body>
</html>
