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

## Deployment status

This directory is an implementation scaffold. Do not run the migration in production until it has been reviewed against the live Supabase schema and tested in a staging project. Keep Supabase service-role credentials out of browser code and Git history.
