# UDC-5952 / UDC-6008 / UDC-5953 (SFDC work) — Nucleus events to SFDC
Salesforce-only implementation that receives `nucleus.message.created` and `nucleus.uassistOrder.returned` from AWS EventBridge (routing in UDC-6009, not built here, only enabled) and sends team emails / updates `uassistReturned__c`.
Target org: `qa` (ulab--staging). Branch: `feature/UDC-5952-nucleus-email`. Source of truth: `jira/user_stories.md`.

## Specs

- S1 (UDC-5952): "Set up the email template in SFDC for the Return to CRB and Return to uAssist notifications."
- S2 (UDC-6008): "SFDC sends an email with the given message body when triggered by an AWS event."
- S3 (UDC-5953 SFDC work): "New field uassistReturned__c (checkbox) on the order object, set on both the uAssist order and the aligner order."
- S4: "Subscribe to both events from the bus (routing in UDC-6009)." Decision L5: inbound Apex REST endpoint `POST /services/apexrest/nucleus/events` receiving the EventBridge Detail as-is.
- S5: "Duplicate check: skip an event whose eventType + payload.messageEventId was already processed. Nucleus retries failed publishes." / "id changes on every publish, including retries. Use payload.messageEventId for duplicate checks, not id."
- S6: "Order of returns: a return can be undone (to uAssist, then back to CRB). Ignore a returned event whose eventTimestamp is older than the one already applied to that order."
- S7: "Return event: find the order by orderId__c = fieldValue and set uassistReturned__c. Same handling as the existing nucleus.uassistOrder.statusChanged record lookup. No email."
- S8: "Message event, order links: use sfdcuAssistOrderId / sfdcAlignerOrderId when present. When an SFDC id is null (order not yet synced), look the order up by orderId__c = uassistOrderId / alignerOrderId."
- S9: "Emails (message event only): To: receiverEmail / Subject: emailHeader / Reply-To: senderEmail when present / Body: sender name and role, receiverTeam, messageSubject, messageBody, the clinicalViewUrl link, and links to the uAssist and aligner order records." Decision L5: sent from Org-Wide Email Address `support@ulabsystems.com`; Classic HTML email template editable by admins.
- S10 (acceptance criteria, verbatim):
  - "An internal CRB message to uAssist Team emails the uAssist group address (uassist@mailinator.com in QA) with the header \"Message from Communication System\"."
  - "A reply goes to the original sender's own email."
  - "Return to uAssist: two returned events set uassistReturned__c = true on both the uAssist order and the aligner order. The reason message emails the uAssist team with header \"Case returned to uAssist\"."
  - "Return to CRB: both orders get uassistReturned__c = false. The reason message emails the CRB team with header \"Case returned to CRB\"."
  - "A returned event never sends an email."
  - "The same eventType + messageEventId received twice produces one update (or one email)."
  - "An older returned event arriving after a newer one does not overwrite the field."
  - "The email's order links and clinical view link open the right records."
- S11 (UDC-6009 enablement, SFDC side only): the endpoint, fields and permissions exist so that "Both new event types reach SFDC from event-stream-bus in QA." Document the contract for infra (endpoint, auth as API User, response codes).
- S12 Samples (verbatim from jira, used as test fixtures): message.created `messageEventId "30995"`, `receiverEmail "uassist@mailinator.com"`, `sfdcuAssistOrderId "a0FRK00000Hstdd2AB"`, `sfdcAlignerOrderId "a0FRK00000HyIBe2AN"`, `clinicalViewUrl "https://qa.udesign.cloud/clinical/patient/90288/case/642575/treat"`; returned `{"messageEventId": "1346223:0:2026-11-27T16:31:58+00:00", "fieldName": "orderId__c", "fieldValue": "1346223", "uassistReturned__c": false, "eventTimestamp": "2026-11-27T16:31:58+00:00"}`.

Out of scope: AWS/Nucleus infra (UDC-6009 build), UDC-5953 sections before "SFDC work".

## Design (agreed)

- `uLab_Order__c.uassistReturned__c` (Checkbox) + `uLab_Order__c.uassistReturnedAt__c` (Date/Time, last applied eventTimestamp) — S3, S6.
- `Nucleus_Event__c` log object, unique External ID `Event_Key__c = eventType + '|' + messageEventId`; terminal statuses (`Processed`, `Stale Ignored`) count as already processed; `Failed` / `Order Not Found` are re-processed on redelivery — S5.
- `NucleusEventResource` (@RestResource `/nucleus/events`) → `NucleusEventService`. Responses: 200 processed / duplicate / stale, 400 invalid payload, 404 order not found (returned), 500 unexpected (EventBridge retries).
- Email: `Messaging.renderStoredEmailTemplate(template, null, logRecordId)` + OWEA from `Nucleus_Event_Setting__mdt` (Default) — S1, S2, S9.
- Permission set `Nucleus_Event_Integration` for API User (endpoint class, log object, new order fields) — S11.

### Design detail (workers read this)

- T1 metadata is already written under `force-app/main/default` (objects/uLab_Order__c/fields, objects/Nucleus_Event__c, objects/Nucleus_Event_Setting__mdt, customMetadata/Nucleus_Event_Setting.Default, permissionsets/Nucleus_Event_Integration). Field API names there are the contract; add fields only if strictly needed and add them to the permission set.
- `NucleusEventResource` (global, `@RestResource(urlMapping='/nucleus/events/*')`, `@HttpPost`): reads `RestContext.request.requestBody`, delegates to `NucleusEventService.handle(String body)`, writes JSON `{"outcome":..., "message":..., "eventLogId":...}` and the status code.
- Body = EventBridge Detail (`{id, timestamp, eventType, source, message, userContext, payload, priority}`). If the body is a full EventBridge event (has a `detail` object), unwrap `detail`.
- Outcomes / HTTP: `processed` 200, `duplicate` 200, `stale_ignored` 200, `invalid` 400 (malformed JSON, missing payload/eventType/messageEventId, unsupported eventType, returned: fieldName != `orderId__c`, missing fieldValue, non-boolean `uassistReturned__c`, unparseable `eventTimestamp`; message: missing `emailHeader` or `receiverEmail`) — 400 writes no log row; `order_not_found` 409 (returned event, logged `Order Not Found`; 409 so EventBridge retries until the order syncs — changed from 404, see L7); `ambiguous_order` 422 (more than one uLab_Order__c with that orderId__c, logged `Failed`); `error` 500 (unexpected exception incl. email send failure: rollback to savepoint, then upsert log `Failed` with detail; EventBridge retries).
- Dedupe: `Event_Key__c = eventType + '|' + messageEventId`. Existing row with Status `Processed` or `Stale Ignored` → `duplicate`, no side effects. Existing `Order Not Found`/`Failed` row → process again, reusing the row. A DUPLICATE_VALUE DmlException on the key (concurrent delivery) → rollback, `duplicate`.
- Returned: `SELECT ... FROM uLab_Order__c WHERE orderId__c = :fieldValue LIMIT 2 FOR UPDATE`. If `uassistReturnedAt__c != null && eventTimestamp < uassistReturnedAt__c` → `Stale Ignored` (field untouched). Else set `uassistReturned__c` and `uassistReturnedAt__c = eventTimestamp`. Never sends email. Log: Returned_Order__c, Field_Value__c, uAssist_Returned__c, Event_Timestamp__c.
- Message: resolve each order by SFDC id first (valid uLab_Order__c id that exists), else by `orderId__c` = nucleus id (number → string). Link = `URL.getOrgDomainUrl().toExternalForm() + '/lightning/r/uLab_Order__c/' + id + '/view'`; if unresolved but the SFDC id is a valid uLab_Order__c id format, link from it. Store `Clinical_View_Url__c` only when it starts with `https://` (else null + note in Status_Detail__c). Upsert the log (Status `Processed`), then `Messaging.renderStoredEmailTemplate(templateId, null, log.Id)` with template DeveloperName from `Nucleus_Event_Setting__mdt.Default.Email_Template__c`; To = receiverEmail split on `,`/`;` trimmed; Reply-To = senderEmail when non-blank; OWEA by address from the setting (`support@ulabsystems.com`; if not found send without OWEA and note it); `setSaveAsActivity(false)`; `Messaging.sendEmail(..., true)`. Keep a `@TestVisible static List<Messaging.SingleEmailMessage> sentEmails` for tests.
- Template: folder `email/Nucleus_Notifications` (EmailFolder, Public), Classic custom HTML template `Nucleus_Team_Message` (type `custom`, uiType Aloha, subject `{!Nucleus_Event__c.Email_Header__c}`), body with sender name and role, receiver team, message subject, message body, clinical view link, uAssist order link, aligner order link. User-provided text must not be able to inject HTML: verify empirically whether merge values are escaped and newlines preserved; if not, have Apex store an escaped copy and merge that.
- Service sharing: `without sharing` (integration must locate any order by orderId__c, same as the existing API User upserts); document why in a class comment.
- Tests: `NucleusEventServiceTest` through the public REST interface (`RestContext`), data via `ULabOrderTestDataFactory` with orderId__c values from S12. Assert status code, outcome, order field values, log rows/status, `Limits.getEmailInvocations()`, and the rendered email (to, subject, reply-to, OWEA, body content, links).

## Tasks

| ID | Specs | Route | Status | Commit |
|---|---|---|---|---|
| T1 Data model: order fields, `Nucleus_Event__c`, settings CMDT, permission set | S3, S5, S6, S11 | inline | done (check-only deploy OK) | ce142a9 |
| T2 REST endpoint + returned-event processing (dedupe, order, lookup) + Apex tests | S4, S5, S6, S7, S10 | worker mx65d5k3-2-nqpr + inline hardening | done (24/24) | 62a6a62 |
| T3 Message event: Classic HTML template, links, OWEA, Reply-To, send + Apex tests | S1, S2, S8, S9, S10 | merged into T2 | done (24/24) | 62a6a62 |
| T4 QA validation: check-only deploy with tests, independent verify, native review; real deploy only after user OK | S10, S11 | inline + gentle-ai-verify mx65vafb-3-g3ln | check-only 28/28 + verify done (findings fixed); native review approved (L8); real deploy awaits user | (fixes commit below) |
| T5 Contract doc for UDC-6009 (README) | S11 | inline | done | 0ae9184 |
| T6 Review follow-ups R3-001..R3-004 (dedupe race, unrelated DUPLICATE_VALUE, envelope timestamp range, stale comment) | S5, S10, S11 | inline | done (34/34) | 15d9db5 |

## Log

- L1 (user, original request): "vamos a trabajar un nuevo proyecto 'UDC-5952 Email template'. basado en los requerimientos en /jira/user_stories.md, necesito trabajar sobre el sandbox onboarding (ya conectado). tambien ya tienes conectado git."
- L2 (user): "creo que en la 2da pregunta em equivoque. debemos cubrir 5952 y 6008 completas. y 5953 solo la secciones despues de 'SFDC work'. tenemos que trabajar solo dentro de SF."
- L3 (user): "antes de estas preguntas. 1) acabo de incluir UDC-6009 para tu referencia. esta no debemos de trabajarla, pero si habilitarla. 2) tambien agregue un par de ejemplos de los payloads para su referencia. 3) el sandbox correcto no es onboarding, sino QA (STAGING). 4) vuelve a realizar el analisis/exploracion antes de continuar con decisiones y diseno."
- L4 (evidence, QA): no inbound Nucleus Apex exists; existing statusChanged inbound is AWS writing uLab_Order__c via REST as `API User` (profile uLab SysAdmin) by External ID `orderId__c` (Text 255, External ID, not unique in QA); outbound Event Relay `AWS_QA_SFDC_Event_Bridge`. Sample orders confirmed: 1346197 = Cloud_uAssist_Order a0FRK00000Hstdd2AB, 1346217 = Aligner_Order a0FRK00000HyIBe2AN, 1346223 = Aligner_Order. OWEA `support@ulabsystems.com` exists in QA (noreply@ does not). Reusable: `ULabOrderTestDataFactory`, pattern `EmailAlertReaderQueueable` (renderStoredEmailTemplate + OWEA).
- L6 (evidence): check-only deploy to qa `sf project deploy start --dry-run ... --tests NucleusEventServiceTest`: Succeeded, 24/24 tests, NucleusEventService 285/312 (91.3%), NucleusEventResource 11/11. Classic HTML merge escapes markup and keeps newlines as <br> (pinned by test). Hardening (RED observed then GREEN): eventType compared case-sensitively; malformed senderEmail sent without Reply-To and noted. API 67 runs DB ops in user mode, so the service uses explicit SYSTEM_MODE. Slice boundary: one feature commit 62a6a62 (~1.3k lines, code+tests of one behavior); delivery shape chosen at publish time.
- L7 (evidence, independent verify mx65vafb-3-g3ln): S5/S7/S11 partial. Fixed inline with RED->GREEN: F1 fail() never overwrites a terminal row (returns duplicate); F2 duplicate key detected by status code only; F3 order_not_found returns 409 (EventBridge retries 409, not 404); F4 malformed receiverEmail -> 400; F7 any parse exception -> 400; F8 permission set viewAllRecords false; F5 README states the real gate (OAuth token of API User). Added tests: equal timestamp applied, CRB return logs both orders, malformed recipient, huge timestamp. Check-only: Succeeded, 28/28, NucleusEventService 295/326 (90.5%), NucleusEventResource 11/11. Unverified in org: real concurrent double POST (not authorized).
- L5 (user decisions): "1A 2A 3A" → 1A Apex REST `/nucleus/events`; 2A OWEA `support@ulabsystems.com`; 3A Classic HTML template.
- L8 (evidence, native review review-71a290327e005ed9, base 230f40f, committedOnly): approved and acknowledged (authority burned). Lenses risk/resilience/reliability. 6 non-blocking advisory findings for later work: R1-001 clinicalViewUrl any https host + unrestricted receiverEmail (phishing defense-in-depth); R1-002 email folder Public ReadWrite; R3-001 message-event dedupe race when no log row exists (second upsert updates, second email); R3-002 any DUPLICATE_VALUE (e.g. from order triggers) mapped to 200 duplicate; R3-003 envelope timestamp in ms not range-checked -> 500 loop; R3-004 stale '404 order_not_found' comment in NucleusEventResource.
- L9 (user): "1" → fix at least R3-001..R3-004 first (RED tests, check-only again, separate commit), real deploy after. Design: claim row inserted (not upserted) when no log row exists, so a concurrent delivery hits DUPLICATE_VALUE on Event_Key__c; then terminal concurrent row → 200 duplicate, non-terminal → 409 concurrent_delivery (retry); any other DUPLICATE_VALUE → 500 Failed; envelope timestamp >= 1e11 read as milliseconds, outside 1970..4000 → 400. R1-001/R1-002 deferred.
- L10 (evidence): RED check-only (seams only, no behavior change): 5 expected failures (concurrent terminal -> processed+email; concurrent non-terminal -> 200; unrelated DUPLICATE_VALUE -> 200 duplicate; ms timestamp -> 500 FIELD_INTEGRITY; out-of-range -> 500). GREEN check-only: Succeeded 34/34, NucleusEventService 338/354 (95.5%), NucleusEventResource 11/11. Commit 15d9db5.
- L11 (slice boundary): branch now 2441 authored lines in 6 commits since origin/main; 15d9db5 is its own reviewable slice (~180 lines, Risk item 4 concurrency). Delivery shape chosen at publish time.
