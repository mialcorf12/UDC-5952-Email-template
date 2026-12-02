# UDC-5952
- Title: SFDC | Email template from SFDC
- Description: Set up the email template in SFDC for the Return to CRB and Return to uAssist notifications.

# UDC-5953
- Title: SFDC | SFDC field to be captured the Return to CRB and Return to uAssist actions
- Description: Add an SFDC field to capture the Return to CRB and Return to uAssist actions, and send the team emails for internal communication messages (UDC-5951).

- Context

Nucleus (orchestration-service) publishes two events to AWS EventBridge. SFDC consumes them. Nucleus does not send any email itself.

nucleus.message.created is the only email event, including the return emails.

nucleus.uassistOrder.returned is a field update only: it sets uassistReturned__c on one order record and sends no email.

Backend PRs: orchestration-service #187, order-service #361. Group email seed: ulab-db-schemas #366 (UDC-6011).

Infra routing: UDC-6009. Environment values: UDC-6010.

- Event envelope (both events)

EventBridge entry: Source = nucleus-platform, DetailType = the event type, Detail = this JSON:

{
  "id": "<uuid, unique per publish>",
  "timestamp": 1764150000,
  "eventType": "nucleus.message.created | nucleus.uassistOrder.returned",
  "source": "nucleus-platform",
  "message": "<same as eventType>",
  "userContext": {"userId": "<nucleus user id>", "orgId": "<nucleus org id>"},
  "payload": { ... see below ... },
  "priority": 1
}

id changes on every publish, including retries. Use payload.messageEventId for duplicate checks, not id.

- Event 1: nucleus.message.created (sends the email)

Sent for each internal V2 message posted to a team lane (uAssist Team, CRB Team, Training Team, CS Team). It is never sent for doctor-facing messages, the "All" audience, or system messages.

The reason a user types when they click Return to uAssist / Return to CRB is posted as a V2 message to that team's lane, so it arrives as this event with the return header.

Field

Type

Meaning

messageEventId

string

Nucleus message id (message_feed.id). Duplicate-check key.

emailHeader

string

Use it as the email subject. Message from Communication System for a normal message. Case returned to uAssist or Case returned to CRB when the message is the reason for a return the sender just made.

senderName

string

First and last name of the person who posted.

senderEmail

string

Their email. May be empty.

senderRole

string

uAssist Team, CRB Team, Training Team, CS Team, or Internal User for staff with no team mapping.

receiverTeam

string

The team the message was sent to.

receiverEmail

string

Where to send the email: the team group address, set per environment (mailinator test inboxes in QA, the real group addresses in prod). For a reply, it is the original sender's own email instead.

messageSubject

string

The message subject. May be empty.

messageBody

string

The message text (the return reason for a return email).

uassistOrderId

number or null

Nucleus id (app_order.id) of the case's latest live uAssist order. Matches orderId__c on that SFDC order.

sfdcuAssistOrderId

string or null

SFDC id of that uAssist order (uAssist, Refinement / Retainer / Bracket Removal Uassist). SFDC builds the record link.

alignerOrderId

number or null

Nucleus id (app_order.id) of the case's aligner order (parent order null).

sfdcAlignerOrderId

string or null

SFDC id of that aligner order. SFDC builds the record link.

clinicalViewUrl

string

uDesign Cloud web link to the case, e.g. https://qa.udesign.cloud/clinical/patient/<patient id>/case/<case id>/treat. May be empty.

Cancelled, Inactive, Quote and voided orders are never picked for the order fields. An order field is null when the case has no such order.

- Event 2: nucleus.uassistOrder.returned (field update only, no email)

Sent when a user clicks Return to uAssist or Return to CRB and the order flag actually changes. Nucleus sends two events per return, one for the uAssist order and one for the aligner order, right after the return is saved.

Field

Type

Meaning

messageEventId

string

<order id>:<0 or 1>:<update time>. Duplicate-check key; the same return of the same order always carries the same value.

fieldName

string

Always orderId__c.

fieldValue

string

Nucleus id of the order to update. Find the SFDC order by orderId__c = this value.

uassistReturned__c

boolean

true = returned to uAssist, false = returned to CRB. Write it to the new field on that order.

eventTimestamp

string

ISO-8601 UTC time the return was saved. Same value on both events of one return.

Sample (Return to uAssist, QA, synthetic):

{"messageEventId": "1346219:1:2026-11-26T20:32:43+00:00", "fieldName": "orderId__c", "fieldValue": "1346219", "uassistReturned__c": true, "eventTimestamp": "2026-11-26T20:32:43+00:00"}
{"messageEventId": "1346223:1:2026-11-26T20:32:43+00:00", "fieldName": "orderId__c", "fieldValue": "1346223", "uassistReturned__c": true, "eventTimestamp": "2026-11-26T20:32:43+00:00"}

- SFDC work

New field uassistReturned__c (checkbox) on the order object, set on both the uAssist order and the aligner order.

Subscribe to both events from the bus (routing in UDC-6009).

Duplicate check: skip an event whose eventType + payload.messageEventId was already processed. Nucleus retries failed publishes.

Order of returns: a return can be undone (to uAssist, then back to CRB). Ignore a returned event whose eventTimestamp is older than the one already applied to that order.

Return event: find the order by orderId__c = fieldValue and set uassistReturned__c. Same handling as the existing nucleus.uassistOrder.statusChanged record lookup. No email.

Message event, order links: use sfdcuAssistOrderId / sfdcAlignerOrderId when present. When an SFDC id is null (order not yet synced), look the order up by orderId__c = uassistOrderId / alignerOrderId.

Emails (message event only):

To: receiverEmail

Subject: emailHeader

Reply-To: senderEmail when present

Body: sender name and role, receiverTeam, messageSubject, messageBody, the clinicalViewUrl link, and links to the uAssist and aligner order records.

Patient and case details in the email are expected and accepted for these internal team inboxes.

- Sample message.created payload (QA, synthetic)

{
  "messageEventId": "30995",
  "emailHeader": "Message from Communication System",
  "senderName": "<name>",
  "senderEmail": "<email>",
  "senderRole": "CRB Team",
  "receiverTeam": "uAssist Team",
  "receiverEmail": "uassist@mailinator.com",
  "messageSubject": "",
  "messageBody": "<message text>",
  "uassistOrderId": 1346197,
  "sfdcuAssistOrderId": "a0FRK00000Hstdd2AB",
  "alignerOrderId": 1346217,
  "sfdcAlignerOrderId": "a0FRK00000HyIBe2AN",
  "clinicalViewUrl": "https://qa.udesign.cloud/clinical/patient/<patient id>/case/<case id>/treat"
}

- Acceptance criteria

An internal CRB message to uAssist Team emails the uAssist group address (uassist@mailinator.com in QA) with the header "Message from Communication System".

A reply goes to the original sender's own email.

Return to uAssist: two returned events set uassistReturned__c = true on both the uAssist order and the aligner order. The reason message emails the uAssist team with header "Case returned to uAssist".

Return to CRB: both orders get uassistReturned__c = false. The reason message emails the CRB team with header "Case returned to CRB".

A returned event never sends an email.

The same eventType + messageEventId received twice produces one update (or one email).

An older returned event arriving after a newer one does not overwrite the field.

The email's order links and clinical view link open the right records.

- Notes

Nucleus switches: MSG_EMAIL_NOTIFICATIONS_ENABLED (on by default; off stops both events). Doctor-to-uAssist emails are off by default (MSG_EMAIL_DOCTOR_TO_UASSIST).

The return email depends on the user posting a reason message. A return without a reason message updates the field but sends no email.

To confirm with SFDC: that orderId__c holds the nucleus id on both the uAssist and the aligner order records.





# UDC-6008
- Title: SFDC | Send email for the given message body triggered from AWS events
- Description: SFDC sends an email with the given message body when triggered by an AWS event.