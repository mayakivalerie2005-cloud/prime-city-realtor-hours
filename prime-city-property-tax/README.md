# PRIME CITY Property Tax Portal

This module is being added alongside the existing Agent Payroll dashboard. It is not a replacement for payroll.

## Property tax rate

The approved PRIME CITY roleplay tax rate is **3% of the property's original purchase price per week**.

`weekly_tax = original_purchase_price * 0.03`

Examples:
- $2,000,000 property: $60,000 per week
- $6,000,000 property: $180,000 per week
- $14,000,000 property: $420,000 per week

The same standard rate applies across Districts 1–6. Store the rate on each generated tax obligation so historical obligations retain the rate that applied when they were created. A future rate change must affect newly generated obligations only, after authorised management approval; it must not rewrite historical amounts. The rate is configurable in the database rather than hard-coded into the browser.

## Shared staff identity

The existing payroll application already authenticates agents through Supabase Auth and maps each auth user to `public.profiles` and `public.agents`. The Property Tax Portal must use that same Supabase project and the same authenticated user. Do not create a second agent account or a second password store.

Homeowners do not receive portal logins. Their records are linked using their Discord user ID, and one owner may have multiple properties.

## Approval policy

The following PRIME CITY staff roles may approve official property and tax submissions:

- Head of Real Estate
- Senior Estate Agent

An agent may submit a property registration or tax-payment record, but it must remain pending until an authorised reviewer approves it. A submitter must never approve their own submission. Admin access alone must not silently grant approval authority; the staff role must be explicitly assigned.

## Ticket workflow

1. Agent claims a Discord ticket.
2. The ticket integration identifies the agent using their Discord user ID linked to their existing staff profile.
3. For a property-purchase ticket, the agent submits the property details to the portal.
4. For a tax-payment ticket, the agent submits the payment details against the relevant property and due period.
5. The submission enters the approval queue and is not counted as an official property or paid tax until approved.
6. Approval/rejection, reviewer, timestamp and reason are retained in an audit trail.

Ticket claiming should be integrated only after the Discord ticket provider and its claim-event format are confirmed. Closing a ticket is not itself approval of a property or payment.

## Owner reminders

The planned notification schedule is:
- 2 days before the weekly tax due date: owner and assigned agent.
- On the due date: owner and assigned agent.
- Overdue: owner, staff and management.
- After payment approval: owner and assigned agent.

Homeowner notifications are sent through Discord DM using the owner's linked Discord user ID. Notification delivery and retry handling must be implemented server-side.

## Existing-system compatibility notes

The current payroll README describes 15%, while the dashboard and payroll script calculate 5%; these must be reconciled separately and must not be changed as part of the property-tax work. The current dashboard also references agent fields and profile fields that are not present in the checked-in `schema.sql` (including rank/deleted_at/login_email). Resolve those existing schema mismatches before extending agent creation or staff-role provisioning.

## Database setup and daily tax cycle

Apply the migrations in filename order after reviewing them against the live Supabase schema:

1. `202612170003_property_tax_workflow.sql`
2. `202612170004_property_staff_roles.sql`
3. `202612170005_require_explicit_property_role.sql`
4. `202612170006_property_tax_cycles_and_payment_safety.sql`
5. `202612170007_property_discord_notifications.sql`
6. `202612170008_property_agent_assignment.sql`
7. `202612170009_property_appointments_tickety.sql`
8. `202612170010_property_appointment_notifications.sql`
9. `202612170011_property_appointment_reminders.sql`

The daily GitHub Actions workflow `.github/workflows/property-tax-cycle.yml` calls the secured `generate_property_tax_cycles` RPC at **01:15 WAT**. It creates weekly obligations for active properties, keeps each obligation at 3% of original purchase price, and marks unpaid due obligations overdue. To enable it, add the Supabase **service-role key** as a GitHub Actions repository secret named `SUPABASE_SERVICE_ROLE_KEY`. Never put this key in the HTML, a public repository file, or a client-side environment variable.

The Discord DM dispatcher is `supabase/functions/property-tax-notifications/index.ts`. Deploy it as the Supabase Edge Function `property-tax-notifications`, then set the Supabase Edge Function secret `DISCORD_BOT_TOKEN` to the bot token using the Supabase secrets interface/CLI. Do not commit the token. The workflow `.github/workflows/property-tax-discord-reminders.yml` invokes it hourly at minute 20 WAT. Add the same GitHub repository secret `SUPABASE_SERVICE_ROLE_KEY` for the workflow. The bot must be in the relevant server and able to create DM channels; users must allow DMs from the bot/server. The queue sends owner and assigned-agent reminders 2 days before due, on the due date, and overdue notices to linked staff/management. Approved tax payments queue a confirmation DM for the owner and assigned agent. Failed sends are retried up to five attempts.

## Appointments and Tickety

The portal now has an Appointments tab. Staff can create an appointment against an active property, optionally link a tax obligation, and enter its Tickety ticket ID. The appointment time is entered and displayed in **WAT (Africa/Lagos)**. A tax-linked appointment request must be made at least two days before the due date.

The existing `tickety-events` Edge Function now processes `ticket.claim` events. It matches the event's `ticketId` and original `claimedBy` Discord user ID to the appointment and an active linked agent, then confirms the appointment and queues a DM to the homeowner and agent. It never treats ticket closure as property or tax approval. Staff can update appointment status in the portal; changes are audited. A 24-hour reminder is queued for the homeowner and assigned agent, using the hourly dispatcher.

The payment workflow also prevents submitted approved/pending amounts from exceeding the remaining balance, and keeps an obligation in payment-pending status while another payment is awaiting review.

## Deployment status and remaining work

The portal and automation workflow are committed, but they are **not live until the database migrations are applied, the GitHub secret is configured, and the portal is published through GitHub Pages**. The portal has not yet been tested against the live Supabase project.

Discord DM reminders, Tickety property-ticket linking, appointment management, and notification retry handling are still outstanding. Keep Supabase service-role credentials out of browser code and Git history.


## Property & Tax Management expansion

Migration `202612170018_property_tax_management_expansion.sql` adds:
- Property staff notes with staff/management visibility.
- Property document links (store files in an access-controlled storage location; the portal stores the link).
- Inspection scheduling and records.
- Tax disputes and management review.
- Management-approved partial or full tax waivers with reasons and audit records.
- Ownership transfer RPC for administrators.
- Partial tax payments. Payments can be smaller than the remaining balance but cannot exceed it; the existing two-day payment window for non-admin staff remains unchanged.

The expanded portal adds homeowner profiles (grouped by linked Discord ID / owner IC number), printable owner tax statements, a WAT calendar of tax due dates/appointments/inspections, CSV tax reporting, inspection scheduling, document links, internal notes, dispute submission/review and waiver controls. Approved payment records can be printed as receipts where enabled in the payment register.

### Apply the expansion

Run `supabase/migrations/202612170018_property_tax_management_expansion.sql` in the Supabase SQL Editor after migrations 003–017. Do not run it against a different Supabase project. It is additive and preserves existing tax obligations and payment history.

### Homeowner Discord balance command

The Edge Function `supabase/functions/homeowner-tax-balance/index.ts` implements a private `/tax-balance` Discord interaction. It identifies the homeowner using the Discord account ID, returns only their linked active properties and outstanding tax balances, and responds ephemerally.

Before this command can work:
1. Deploy the function as `homeowner-tax-balance` using `supabase/config.toml`. JWT verification is disabled only for this endpoint because Discord requests are authenticated by the Ed25519 signature verified inside the function.
2. Add the Discord application's **Public Key** as the Supabase Edge Function secret `DISCORD_PUBLIC_KEY`. Keep the bot token and service-role key server-side only.
3. In the Discord Developer Portal, register a `tax-balance` slash command with no options and set the Interactions Endpoint URL to `https://ujpbjioxnrdnohzlltnt.supabase.co/functions/v1/homeowner-tax-balance`.
4. Complete Discord's endpoint verification and test using a homeowner Discord ID already linked to a property.

The command requires the homeowner's Discord ID to be stored on their property record. Homeowners still do not receive portal logins. A separate payment or property-change action is not exposed through the command; owners must contact the agency/ticket system for those requests.
