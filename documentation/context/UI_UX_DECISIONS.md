# GatherSeat web: UI/UX decisions

The UI is deliberately minimal: server-rendered JSP, one stylesheet (`assets/css/gs.css`), no frontend framework. Written alongside the code, milestone by milestone (M2 to M5 below).

## Pages at a glance
| Page | Who | What it is |
|---|---|---|
| `index.jsp` | everyone | Sign in |
| `register.jsp` | everyone | Create an account (Customer or Manager) |
| `restaurants.jsp` | customers | Restaurant list. Currently an empty shell with no list yet |
| `my-bookings.jsp` | customers | Own bookings, with cancel |
| `staff/home.jsp` | managers | Placeholder dashboard. The path is `/staff/`, not `/manager/`, because Tomcat's own Manager application uses `/manager` and would answer instead of this app |
| `WEB-INF/errors/403.jsp` | anyone refused | "Access denied" card |

## Principles
- **Plain and fast.** Plain HTML forms and full page loads. JavaScript is used only where the page needs live data.
- **One stylesheet.** All styling lives in `gs.css`, using its CSS variables (`--primary`, `--border`, ...) so colours are changed in one place.
- **Accessible by default.** Every input has a visible `<label>`, forms work with the keyboard only, focus is clearly outlined, and errors use `role="alert"`.
- **Responsive.** Layouts use `min()` widths and a single breakpoint, so they work on a phone.

## Authentication pages (M2)
| Decision | Why |
|---|---|
| Login and register are two separate pages, each a single centered card. | One task per page. Nothing competes with the form. |
| Login asks only for email and password. | The minimum needed to sign in. |
| Register asks for name, email, password and account type (Customer or Manager). | The account type is a select, as agreed for the course demo. Anyone can choose Manager. |
| Errors appear inline above the form, and the email (or name) is kept after a failed attempt. | The user does not retype everything. The password is never echoed back. |
| A failed login always says "Invalid email or password." | It does not reveal whether an email is registered. |
| Password rules are short and shown under the field: at least 8 characters. | Clear and checkable before submitting. The server enforces them again. |
| Registering signs the user in immediately. | Saves a step. |
| Signed-in users who open the login or register page are sent to the app. | Avoids a confusing second login form. |
| "Sign out" is a POST button, not a link. | A link could be triggered by another site. The button carries a CSRF token. |

## Roles and navigation (M3)
| Decision | Why |
|---|---|
| The top bar shows only links the user may open: customers see Restaurants and My bookings, managers see Dashboard. | No dead links. Nobody sees a page they would be refused. |
| The signed-in name and role ("Anna (Customer)") sit in the top bar. | The user can always tell which account and role they are using. |
| The logo link goes to the user's own home page (customers: Restaurants, managers: Dashboard). | One predictable way back home. |
| After login or registration, each role lands on its own home page. | Managers do not start on a customer page. |
| Managers get a simple dashboard with a "Coming soon" card. | A real destination, without inventing features that are not built yet. |
| Opening a page the user may not use shows a small "Access denied" card with one link back home. | A clear reason and a way out, instead of a raw server error page. |
| Pages that need sign-in send anonymous visitors to the login page. | The same behaviour for every protected page. |

## My bookings page (M4)
| Decision | Why |
|---|---|
| A single table: Restaurant, Date, Time, Guests, Status. | The few facts a customer needs, readable at a glance. No detail pages. |
| Newest slot first. | The most relevant bookings are at the top. |
| Status is a small coloured label with the word spelled out (Confirmed, Cancelled). | Colour alone is never the only signal. |
| Cancelled bookings stay in the list, greyed out. | The customer can see what happened to a booking. |
| The page says "Loading your bookings...", then the table, or "You have no bookings yet." | The user always knows what the page is doing. |
| Load failures show a red message in the same place, not a blank page. | The user knows to try again. |
| The page text says "Only you can see them." | Tells customers their bookings are private. The server enforces it using the signed-in session. |
| Dates are shown in the browser's English (UK) format, for example "Tue, 1 Dec 2026", with 24-hour times. | Unambiguous. Slot times have no time zone, so they are shown as stored. |
| The table scrolls sideways on small screens instead of squeezing. | Stays readable on a phone. |

## Cancelling a booking (M5)
| Decision | Why |
|---|---|
| A red "Cancel" button appears only on confirmed bookings. | Cancelled bookings have nothing left to do. |
| Clicking it opens the browser's own confirm dialog that names the restaurant and the time. | Cancelling frees the table and cannot be undone. A native dialog is simple, accessible and needs no extra code. |
| While the request runs the button is disabled and reads "Cancelling...". | Prevents double clicks and shows that something is happening. |
| Results appear in a notice above the table: green for success, amber for "not confirmed yet", red for failure. | Colour plus clear wording. The notice is announced to screen readers. |
| If no reply arrives in time the page says "We could not confirm the cancellation yet. Please check again in a moment." and refreshes the list. | A timeout is not a failure. The booking may already be cancelled, so the page never claims either. |
| Clicking Cancel again after that unknown result repeats the same request. | The server treats it as a retry and cannot cancel twice. |
| The list reloads after every attempt, whatever the result. | The table always shows the stored state. |
| Refusals use one generic message ("This booking could not be cancelled."). | The user gets a clear outcome without internal details. |

## Group bookings (December 2026)

- **Start in the existing panel.** "Book for a group" is a checkbox in the Find a table summary. It adds one field for emails (commas, spaces or new lines) and a live count ("You + 2 invited = 3 guests"). The button changes to "Hold table for group". The Guests number of the search is replaced by invitees + 1, because the party is whoever is invited.
- **Say what the hold means** before it happens: the panel explains that a table is held for 15 minutes while friends respond.
- **One page per group** (`group.jsp?id=`): status, a countdown (counted from the database's seconds, so it needs no clock of its own and is not announced every second), the people with their answer as icon plus word, and the actions that make sense for the role. Organizer: Confirm booking for N, Cancel group. Invitee: Join group, Decline.
- **Confirm shows the consequence** in a dialog: the booking is for the people who joined, and anyone who has not answered is left out.
- **Invitees are told on My bookings.** A "Group bookings" section appears above the tabs only when there is something to do (a hold, an invitation, or a group joined). Groups never block the bookings list: if they fail to load, the section stays hidden.
- **Emails are for the organizer only.** Invitees see names.
- **Same retry rules as bookings.** Every action has a token. An unknown outcome keeps it, so "Check again" repeats the same request. The create token also depends on the invitees, because the same token with different people would be refused.
- **Polling.** The group page reloads every 4 seconds while pending and stops once the group is decided.

## Notifications (December 2026)

- **The bell is the one place.** It shows the number of unread notifications (9+ above nine) and its label says so for screen readers ("Notifications, 3 unread"). The panel lists the 20 newest with the time, and each one links to where you act (My bookings or the group page).
- **Unread is a left border, a stronger weight and a hidden "Unread." for screen readers**, not colour alone.
- **Opening the bell clears the count at once** but keeps the unread markers while the panel is open, so you can see which ones were new. They disappear at the next refresh.
- **Toasts only for what other people did** (invitation, an answer, group confirmed, cancelled or expired). A booking you just made or cancelled already shows its own message, so a second toast would repeat it. Not more than three toasts per refresh, and none on page load.
- **Quiet when nothing happens:** polling stops while the tab is hidden and restarts when it is shown. If the server cannot be reached, the bell keeps what it had.

## UI revamp (November 2026)

- **Design system:** one hand-written stylesheet (`assets/css/gs.css`) with tokens (colour, spacing, radius, elevation), light and dark themes (system preference, manual toggle saved in `localStorage`), and a self-hosted Inter font. No framework and no build step.
- **Icons:** one inline SVG sprite (`WEB-INF/jspf/icons.jspf`). Status is always icon plus word, never colour alone.
- **Shell:** shared `head-public.jspf`, `head.jspf`, `nav.jspf`, `footer.jspf`. Sticky header, mobile menu, connection dot, notification bell, user menu with theme toggle.
- **Find a table:** OpenTable/Resy pattern. Sticky search bar (date with previous/next day, guests stepper, quick dates), restaurant cards with time pills, booking summary as a side panel on desktop and a bottom sheet on small screens.
- **My bookings:** Upcoming and Past & cancelled tabs, one card per booking, cancel asks for confirmation in a dialog.
- **Accessibility:** skip link, visible focus ring, labelled landmarks, live regions, keyboard-operable menus, tabs and dialogs, `prefers-reduced-motion` respected.
- **Unchanged:** all API calls, retry tokens (idempotency) and the UNKNOWN-outcome flow.
