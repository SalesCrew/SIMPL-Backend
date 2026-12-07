# SIMPL workspace email

SIMPL sends email for five committed workspace events:

- a new card;
- a new comment;
- a card marked as read;
- a card marked as completed;
- a card is archived.

The existing `private.publish_workspace_notification` function determines the recipients. It includes every active profile that can currently access the workspace and excludes the actor. The email outbox mirrors those per-recipient notification rows, so workspace isolation and pairwise NDA blocks are not reimplemented in application code.

Before each delivery, `claim_email_outbox` checks the recipient's active state and workspace access again. If access was removed after the event, the job is discarded without revealing its content. Jobs use leases, retry with exponential backoff and stop after eight failed attempts. Terminal delivery records are retained for 30 days.

Each person can open their avatar in the top-right corner and control email independently. The switches are hierarchical: the master switch controls all email, event switches control the five event types above, a workspace switch controls everything in that workspace, and project switches refine the projects inside it. Missing preference rows mean enabled, which preserves the existing delivery behaviour until somebody changes a switch. In-app bell notifications are separate and stay active.

Preferences live in the owner-scoped `email_notification_settings`, `email_notification_workspace_preferences` and `email_notification_project_preferences` tables. Row Level Security allows a signed-in person to read and change only their own preferences for workspaces and projects they can access. The database checks the effective preference when it creates an outbox job and checks it again immediately before claiming the job, so disabling a category also suppresses matching work that was still waiting to send.

Production uses Exchange Web Services with NTLM over HTTPS because outbound SMTP is unavailable on Railway plans below Pro. The worker verifies the mailbox with `GetFolder` and sends one message with `CreateItem` / `SendAndSaveCopy`. SMTP remains available as a configuration fallback. EWS sends from the authenticated Exchange mailbox; `SMTP_FROM` is used only by the SMTP transport and remains part of the shared rendering configuration.

The production HTML uses the verified Outlook-safe SIMPL template: the brand sits in the first row of the rounded white card, Outlook desktop receives a fixed VML shell, and other clients receive the responsive rounded version. The text-only alternative contains the same event, card, workspace and timestamp information. Both versions link `In SIMPL öffnen` to `/?card=<card-id>`; after authentication the frontend verifies access, selects the card's workspace, opens its active or archived detail view, and consumes the URL parameter.

## Railway variables

Add these service variables to the existing SIMPL backend service:

| Variable | Value |
| --- | --- |
| `EMAIL_TRANSPORT` | `ews` |
| `OUTLOOK_PROVIDER` | `ews_ntlm` |
| `OUTLOOK_EWS_URL` | HTTPS EWS endpoint |
| `OUTLOOK_EWS_EMAIL` | Existing Exchange account identity |
| `OUTLOOK_EWS_PASSWORD` | Existing Exchange account password |
| `OUTLOOK_EWS_CONTENT_TYPE` | `text/xml; charset=utf-8` |
| `OUTLOOK_TIMEOUT_MS` | `30000` |
| `SMTP_FROM` | Approved sender address for the SMTP fallback |
| `SMTP_FROM_NAME` | `SIMPL` |
| `APP_URL` | `https://get-simpl.vercel.app` |

When `EMAIL_TRANSPORT=smtp`, configure the SMTP fallback instead:

| Variable | Value |
| --- | --- |
| `SMTP_HOST` | SMTP server hostname |
| `SMTP_PORT` | `587` for STARTTLS |
| `SMTP_USER` | SMTP-out account username |
| `SMTP_PASSWORD` | SMTP-out account password |

Keep `SUPABASE_URL` and `SUPABASE_SECRET_KEY` configured as before. Never add EWS or SMTP credentials to Git, frontend variables, logs or browser code.

After a supported action commits, the signed-in frontend calls `POST /api/email/dispatch` with its Supabase bearer token. Railway returns `202` immediately and owns the EWS delivery even if the browser disconnects. The outbox remains the durable source of truth, and a failed delivery schedules a one-shot exponential-backoff retry tied to that event. Startup performs one recovery pass for committed work left by a prior process.

Not every writer calls the dispatch API: the native Mac app and direct database status changes write through Supabase only. Their jobs previously waited until the next web action woke the worker (for example all mails of 10 November went out on 11 November at 12:08). The worker therefore also runs a safety sweep every 60 seconds (`EMAIL_SAFETY_SWEEP_MS` in `src/email-notifications.ts`; no Railway variable is needed, and the old `EMAIL_POLL_INTERVAL_MS` stays unused). A sweep is one `claim_email_outbox` call; it skips while a drain is running and never cancels a pending backoff retry. When a sweep finds work, Railway logs `SIMPL email sweep picked up unannounced jobs` with the claimed count, which shows how much mail arrived without a dispatch request.

`GET /api/health` reports `emailConfigured: true` only when the selected transport's required variables are present and valid, plus `emailDeliveryMode: "event+sweep"`. Railway logs `SIMPL event email delivery ready.` after it verifies the EWS mailbox or SMTP connection, `SIMPL email dispatch accepted` for action wake-ups, and `SIMPL email delivery sent` after an outbox row is acknowledged. It logs only event names, outbox IDs and bounded error codes—never credentials, recipient addresses or message bodies.
