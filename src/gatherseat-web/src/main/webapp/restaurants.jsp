
<%@ page contentType="text/html;charset=UTF-8" language="java" %>

<!DOCTYPE html>
<html lang="en">
<head>
    <title>Find a table – GatherSeat</title>
    <%@ include file="/WEB-INF/jspf/head.jspf" %>
</head>

<body data-ctx="${pageContext.request.contextPath}"
      data-user-id="<c:out value='${sessionScope.user.id}'/>">

<%@ include file="/WEB-INF/jspf/nav.jspf" %>

<main class="container">
    <div class="page-header">
        <h1>Find a table</h1>
        <p class="muted">Choose a date and the number of guests, then pick a time.</p>
    </div>

    <form id="search-form" class="search-row" novalidate>
        <div class="field">
            <label for="search-date">Date</label>
            <input id="search-date" name="date" type="date" required>
        </div>
        <div class="field">
            <label for="search-guests">Guests</label>
            <input id="search-guests" name="guests" type="number" min="1" max="20" value="2" inputmode="numeric" required>
        </div>
        <button type="submit" class="btn">Search</button>
    </form>

    <p id="booking-notice" class="notice" role="status" aria-live="polite" hidden></p>
    <p id="search-status" class="muted" aria-live="polite"></p>

    <div id="results"></div>

    <section id="confirm-panel" class="card confirm-panel" aria-labelledby="confirm-title" hidden>
        <h2 id="confirm-title">Confirm booking</h2>
        <dl class="summary">
            <dt>Restaurant</dt><dd id="confirm-restaurant"></dd>
            <dt>Date</dt><dd id="confirm-date"></dd>
            <dt>Time</dt><dd id="confirm-time"></dd>
            <dt>Guests</dt><dd id="confirm-guests"></dd>
        </dl>
        <div class="actions">
            <button id="confirm-button" type="button" class="btn">Confirm booking</button>
            <button id="confirm-back" type="button" class="btn btn-secondary">Back</button>
        </div>
    </section>
</main>

<script defer src="${pageContext.request.contextPath}/assets/js/pages/restaurants.js"></script>
</body>
</html>
