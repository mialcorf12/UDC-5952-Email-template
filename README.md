# UDC-5952 / UDC-6008 / UDC-5953 — Nucleus events in Salesforce

Salesforce receives two Nucleus events from AWS EventBridge and acts on them:

| Event | What Salesforce does |
|---|---|
| `nucleus.message.created` | Sends the team email (template `Nucleus_Team_Message`). Never updates orders. |
| `nucleus.uassistOrder.returned` | Sets `uLab_Order__c.uassistReturned__c` on the order whose `orderId__c` = `fieldValue`. Never sends email. |

AWS routing is UDC-6009 (not in this repository). This document is the contract that UDC-6009 configures against.

## Endpoint contract (for UDC-6009)

- **URL:** `POST https://<my-domain>/services/apexrest/nucleus/events`
  - QA: `https://ulab--staging.sandbox.my.salesforce.com/services/apexrest/nucleus/events`
- **Auth:** OAuth as the integration user (`API User`), same connection used for the existing `nucleus.uassistOrder.statusChanged` updates. Assign permission set `Nucleus_Event_Integration` (Apex class access). The real gate is the OAuth token: `API User` has the uLab SysAdmin profile, and the service runs in system mode, so whoever holds that token can send these emails and set `uassistReturned__c` on any order.
- **Body:** the EventBridge `detail` object as published by Nucleus (`{ id, timestamp, eventType, source, message, userContext, payload, priority }`). A full EventBridge event (with a `detail` object) is also accepted and unwrapped. `timestamp` is epoch seconds; a value of 100000000000 or more is read as epoch milliseconds, and a negative value or one past year 4000 is rejected with 400.
- **Header:** `Content-Type: application/json`.
- **Case:** `eventType` must match exactly (`nucleus.message.created`, `nucleus.uassistOrder.returned`); any other value or casing is rejected with 400.

### Responses

Body: `{ "outcome": "...", "message": "...", "eventLogId": "..." }`

| HTTP | outcome | Meaning | EventBridge retries? |
|---|---|---|---|
| 200 | `processed` | Email sent or order updated. | No |
| 200 | `duplicate` | Same `eventType` + `payload.messageEventId` already processed. Nothing done. | No |
| 200 | `stale_ignored` | Returned event older than the one already applied to that order. Field untouched. | No |
| 400 | `invalid` | Malformed JSON, unsupported `eventType`, missing required fields, or a malformed `receiverEmail` address. Nothing stored. | No |
| 409 | `order_not_found` | Returned event for an `orderId__c` that does not exist in Salesforce yet. Logged as `Order Not Found`; EventBridge retries, and the event is applied once the order syncs. If it never syncs, it ends in the dead-letter queue. | Yes |
| 409 | `concurrent_delivery` | Another delivery of the same `eventType` + `payload.messageEventId` arrived at the same time, as its first delivery, and has not completed. Nothing done; the retry is answered `duplicate` or processed. Redeliveries of an event already logged as `Failed` or `Order Not Found` do not get this code: they wait on that log row's lock until the other delivery finishes. | Yes |
| 422 | `ambiguous_order` | More than one order has that `orderId__c`. Logged as `Failed`. | No |
| 500 | `error` | Unexpected failure (for example the email could not be sent, or a database error during processing, including a duplicate-value error raised by order automation, or a lock wait that timed out under concurrent deliveries). Nothing applied; logged as `Failed`. | Yes |

## Rules

- **Duplicate check:** key = `eventType` + `|` + `payload.messageEventId` (`Nucleus_Event__c.Event_Key__c`, unique). The envelope `id` is not used, because it changes on every publish.
- **Order of returns:** each order stores the last applied `eventTimestamp` in `uassistReturnedAt__c`. A returned event with an older `eventTimestamp` is ignored; an equal one is applied (the later delivery wins, at second precision).
- **Email (message event):**
  - To `receiverEmail`, with `emailHeader` as the subject.
  - Reply-To is `senderEmail` when present and well formed. A malformed `senderEmail` is noted on the log and the email is sent without Reply-To.
  - Sent from the Org-Wide Email Address `support@ulabsystems.com`.
  - Order links use `sfdcuAssistOrderId` / `sfdcAlignerOrderId`. When one of those is null, the order is looked up by `orderId__c` = `uassistOrderId` / `alignerOrderId`.
  - `clinicalViewUrl` is linked only when it starts with `https://`.

## Configuration

| Item | Where |
|---|---|
| From address and template | Custom Metadata `Nucleus_Event_Setting__mdt` → record `Default` (`Org_Wide_Email_Address__c`, `Email_Template__c`). |
| Email wording | Classic email template `Nucleus_Team_Message` (folder `Nucleus Notifications`). Admins can edit it without a deploy. |
| Event log | Object `Nucleus_Event__c`, with one row per event and its `Status__c`: `Processed`, `Stale Ignored`, `Order Not Found` or `Failed`. A failure never overwrites a row another delivery already marked `Processed` or `Stale Ignored`. |

## Deploy

```bash
sf project deploy start -o qa --source-dir force-app/main/default \
  --test-level RunSpecifiedTests --tests NucleusEventServiceTest
```

After the deploy, assign permission set `Nucleus_Event_Integration` to `API User`.
