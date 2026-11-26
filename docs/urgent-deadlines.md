# Fixed Urgent deadlines

Production migration: 20261126151120_fixed_urgent_deadlines.sql.

Every workspace owns one immutable system label (system_key = urgent). cards.urgent_due_on is the inclusive Europe/Vienna calendar day. Its presence controls the label atomically. Imported due_at and all historical card data are preserved. New or changed deadlines cannot be in the past; unchanged overdue cards remain editable. Existing conflict-checked card edit undo restores the date, labels and activation timestamp together.

urgent_marked_at is server-owned and retains activation order when deadlines tie. Regular members can set, edit and remove urgency through existing card permissions. Workspace creation seeds the protected label. No new privileged HTTP endpoint or client credential is introduced.

Verification: supabase/tests/urgent_deadlines.sql exercises existing authenticated admin and member sessions entirely inside a rolled-back SQL subtransaction. It covers creation, required/valid dates, tag synchronization, timestamp tamper protection, edit history and undo, fixed-label protection and future workspace seeding. No QA card, activity or email outbox row persists. Session identifiers never leave Postgres.

Web cards remain in their original column, ordered by deadline then activation time ahead of manually positioned ordinary cards. Urgent is a filter, not a new column. Project label filters use stable label IDs; PULSE is the current name of the former MEGA label.
