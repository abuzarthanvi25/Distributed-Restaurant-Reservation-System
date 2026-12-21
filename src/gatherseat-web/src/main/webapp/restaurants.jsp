<%@ page contentType="text/html;charset=UTF-8" language="java" %>

<!DOCTYPE html>
<html lang="en">
<head>
    <%@ include file="/WEB-INF/jspf/head.jspf" %>
    <title>Find a table – GatherSeat</title>
</head>

<body data-ctx="${pageContext.request.contextPath}"
      data-user-id="<c:out value='${sessionScope.user.id}'/>">

<%@ include file="/WEB-INF/jspf/nav.jspf" %>

<main class="container" id="main">
    <div class="page-header">
        <h1>Find a table</h1>
        <p>Choose a day and party size, then pick a time.</p>
    </div>

    <div class="search-bar">
        <form id="search-form" class="search-form" novalidate>
            <div class="search-fields">
                <div class="date-field">
                    <button type="button" id="day-prev" class="icon-btn btn-secondary" aria-label="Previous day">
                        <svg class="icon" aria-hidden="true"><use href="#i-chevron-left"/></svg>
                    </button>
                    <div class="field">
                        <label for="search-date">Date</label>
                        <input id="search-date" name="date" type="date" required>
                    </div>
                    <button type="button" id="day-next" class="icon-btn btn-secondary" aria-label="Next day">
                        <svg class="icon" aria-hidden="true"><use href="#i-chevron-right"/></svg>
                    </button>
                </div>
                <div class="stepper">
                    <button type="button" id="guests-minus" class="icon-btn btn-secondary" aria-label="Fewer guests">
                        <svg class="icon" aria-hidden="true"><use href="#i-minus"/></svg>
                    </button>
                    <div class="field">
                        <label for="search-guests">Guests</label>
                        <input id="search-guests" name="guests" type="number" min="1" max="20" value="2" inputmode="numeric" required>
                    </div>
                    <button type="button" id="guests-plus" class="icon-btn btn-secondary" aria-label="More guests">
                        <svg class="icon" aria-hidden="true"><use href="#i-plus"/></svg>
                    </button>
                </div>
            </div>
            <button type="submit" id="search-button" class="btn">
                <svg class="icon" aria-hidden="true"><use href="#i-search"/></svg> Find a table
            </button>
            <div class="quick" role="group" aria-label="Quick dates">
                <button type="button" class="chip" data-offset="0">Today</button>
                <button type="button" class="chip" data-offset="1">Tomorrow</button>
                <button type="button" class="chip" data-offset="2">In 2 days</button>
            </div>
        </form>
    </div>

    <p id="booking-notice" class="notice" role="status" aria-live="polite" hidden></p>
    <p id="search-status" class="muted" aria-live="polite"></p>

    <div class="results-layout">
        <div id="results" class="results" aria-busy="false"></div>

        <div id="sheet-backdrop" class="sheet-backdrop" hidden></div>
        <aside id="confirm-panel" class="card summary-panel" aria-labelledby="confirm-title">
            <div id="summary-empty" class="summary-empty">
                <h2>Your booking</h2>
                <p>Select a time to see your booking summary here.</p>
            </div>
            <div id="summary-body" class="stack" hidden>
                <h2 id="confirm-title"><svg class="icon" aria-hidden="true"><use href="#i-calendar"/></svg> Confirm booking</h2>
                <dl class="summary">
                    <dt>Restaurant</dt><dd id="confirm-restaurant"></dd>
                    <dt>Date</dt><dd id="confirm-date"></dd>
                    <dt>Time</dt><dd id="confirm-time"></dd>
                    <dt>Guests</dt><dd id="confirm-guests"></dd>
                </dl>
                <div id="table-pick" class="table-pick" hidden>
                    <span class="muted">Table</span>
                    <span id="table-pick-text" class="table-pick-text" aria-live="polite"></span>
                    <button type="button" id="floor-open" class="btn btn-secondary btn-small" hidden>Choose a table</button>
                </div>
                <label class="check">
                    <input id="group-toggle" type="checkbox">
                    <span>Book for a group (invite friends by email)</span>
                </label>
                <div id="group-fields" class="stack" style="gap:8px" hidden>
                    <div class="field">
                        <label for="invitee-input">Friends' emails</label>
                        <div class="invitee-row">
                            <input id="invitee-input" type="email" inputmode="email" autocomplete="off"
                                   placeholder="friend@example.com" aria-describedby="invitee-help invitee-error">
                            <button type="button" id="invitee-add" class="btn btn-secondary btn-small">Add</button>
                        </div>
                        <span id="invitee-help" class="muted">They must already have a GatherSeat account. Up to 19 people.</span>
                        <span id="invitee-error" class="field-error" role="alert" hidden></span>
                    </div>
                    <ul id="invitee-list" class="chips" aria-label="Invited people"></ul>
                </div>
                <p class="next-step">
                    <svg class="icon" aria-hidden="true"><use href="#i-info"/></svg>
                    <span id="next-step-text">Your table is held as soon as you confirm. You can cancel any time from My bookings.</span>
                </p>
                <div class="stack" style="gap:8px">
                    <button id="confirm-button" type="button" class="btn btn-block">Confirm booking</button>
                    <button id="confirm-back" type="button" class="btn btn-secondary btn-block">Back</button>
                </div>
            </div>
        </aside>
    </div>
</main>

<dialog id="floor-dialog" class="floor-dialog" aria-labelledby="floor-dialog-title">
    <div class="fd-head">
        <div>
            <h2 id="floor-dialog-title">Choose your table</h2>
            <p id="floor-dialog-sub" class="muted"></p>
        </div>
        <button type="button" id="floor-close" class="icon-btn btn-secondary" aria-label="Close the table map">
            <svg class="icon" aria-hidden="true"><use href="#i-x"/></svg>
        </button>
    </div>
    <div class="fd-body">
        <div class="fd-main">
            <p id="floor-message" class="muted" role="status" hidden></p>
            <div id="floor-tabs" class="floor-tabs" role="tablist" aria-label="Areas of the restaurant"></div>
            <div id="floor-scroll" class="floor-scroll"><div id="floor-canvas" class="floor-canvas"></div></div>
            <p id="floor-hint" class="muted" hidden>Swipe sideways to see the whole room.</p>
        </div>
        <aside class="fd-side">
            <div id="floor-detail" class="floor-detail" aria-live="polite"></div>
            <div>
                <h3>Legend</h3>
                <ul id="floor-legend" class="floor-legend" aria-label="Table colours">
                    <li><span class="swatch ft-free"></span>Available</li>
                    <li><span class="swatch ft-small"></span>Too small for your party</li>
                    <li><span class="swatch ft-taken"></span>Taken</li>
                    <li><span class="swatch ft-yours"></span>Yours</li>
                </ul>
            </div>
        </aside>
    </div>
    <div class="fd-foot">
        <button type="button" id="floor-done" class="btn">Done</button>
    </div>
</dialog>

<%@ include file="/WEB-INF/jspf/footer.jspf" %>
<script defer src="${pageContext.request.contextPath}/assets/js/floor.js?v=20261221f"></script>
<script defer src="${pageContext.request.contextPath}/assets/js/pages/restaurants.js?v=20261221f"></script>
</body>
</html>
