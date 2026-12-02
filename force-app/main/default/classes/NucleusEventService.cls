/**
 * UDC-5952 / UDC-6008 / UDC-5953: processes Nucleus events delivered by AWS EventBridge to
 * POST /services/apexrest/nucleus/events (see NucleusEventResource).
 *
 * - nucleus.uassistOrder.returned: finds the uLab_Order__c by orderId__c = payload.fieldValue and sets
 *   uassistReturned__c / uassistReturnedAt__c. Older events than the one already applied are ignored. No email.
 * - nucleus.message.created: logs the message on Nucleus_Event__c and emails receiverEmail with the
 *   Classic HTML template configured in Nucleus_Event_Setting__mdt (Default), from the configured
 *   Org-Wide Email Address, Reply-To senderEmail.
 *
 * Duplicate check: Nucleus_Event__c.Event_Key__c = eventType + '|' + payload.messageEventId (unique).
 * Rows in Processed / Stale Ignored are terminal; Order Not Found / Failed rows are processed again.
 * A first delivery claims the key by inserting its log row before any side effect, so a concurrent
 * delivery of the same event fails on the unique key instead of updating the row and emailing twice.
 *
 * Sharing: "without sharing" and explicit SYSTEM_MODE database operations, because the integration
 * user must locate and update any uLab_Order__c by orderId__c regardless of record ownership, the same
 * way the existing nucleus.uassistOrder.statusChanged upserts by orderId__c work. Access to the endpoint
 * itself is controlled by the Nucleus_Event_Integration permission set (Apex class access).
 */
public without sharing class NucleusEventService {

    public static final String EVENT_MESSAGE_CREATED = 'nucleus.message.created';
    public static final String EVENT_ORDER_RETURNED = 'nucleus.uassistOrder.returned';

    public static final String OUTCOME_PROCESSED = 'processed';
    public static final String OUTCOME_DUPLICATE = 'duplicate';
    public static final String OUTCOME_STALE = 'stale_ignored';
    public static final String OUTCOME_INVALID = 'invalid';
    public static final String OUTCOME_ORDER_NOT_FOUND = 'order_not_found';
    public static final String OUTCOME_AMBIGUOUS = 'ambiguous_order';
    public static final String OUTCOME_CONCURRENT = 'concurrent_delivery';
    public static final String OUTCOME_ERROR = 'error';

    public static final String STATUS_PROCESSED = 'Processed';
    public static final String STATUS_STALE = 'Stale Ignored';
    public static final String STATUS_ORDER_NOT_FOUND = 'Order Not Found';
    public static final String STATUS_FAILED = 'Failed';

    private static final Set<String> TERMINAL_STATUSES = new Set<String>{ STATUS_PROCESSED, STATUS_STALE };
    private static final String SETTING_NAME = 'Default';
    private static final String RETURNED_FIELD_NAME = 'orderId__c';
    private static final Pattern ISO_8601 = Pattern.compile(
        '^(\\d{4})-(\\d{2})-(\\d{2})T(\\d{2}):(\\d{2}):(\\d{2})(\\.\\d+)?(Z|[+-]\\d{2}:?\\d{2})$');
    private static final Pattern SAFE_HTTPS_URL = Pattern.compile('^https://[^\\s"\'<>`]+$');
    private static final Pattern EMAIL_ADDRESS = Pattern.compile('^[^\\s@,;<>"]+@[^\\s@,;<>"]+\\.[^\\s@,;<>"]+$');
    // Envelope timestamps are documented as epoch seconds. 1e11 seconds is about year 5138, past the latest
    // Date/Time value (year 4000), so a value at or above it can only be epoch milliseconds.
    private static final Long MILLIS_THRESHOLD = 100000000000L;
    // Latest value a Salesforce Date/Time field accepts.
    private static final Long MAX_EPOCH_MILLIS = Datetime.newInstanceGmt(4000, 12, 31, 23, 59, 59).getTime();

    /** Emails handed to Messaging.sendEmail in this transaction (assertions in tests). */
    @TestVisible
    static List<Messaging.SingleEmailMessage> sentEmails = new List<Messaging.SingleEmailMessage>();

    /** Test seam: makes the email send fail so the rollback / Failed / redelivery path can be tested. */
    @TestVisible
    static Boolean simulateSendFailure = false;

    /**
     * Test seam: status of a row with the same Event_Key__c that a concurrent delivery commits right after
     * this delivery found no row (a real race cannot be produced inside one Apex test transaction).
     */
    @TestVisible
    static String simulateConcurrentCommitStatus;

    /** Test seam: a DUPLICATE_VALUE DmlException raised by other DML while processing (e.g. order automation). */
    @TestVisible
    static Boolean simulateUnrelatedDuplicateValue = false;

    /** Outcome of one delivery; NucleusEventResource maps it to the HTTP response. */
    public class Result {
        public Integer statusCode;
        public String outcome;
        public String message;
        public Id eventLogId;

        Result(Integer statusCode, String outcome, String message, Id eventLogId) {
            this.statusCode = statusCode;
            this.outcome = outcome;
            this.message = message;
            this.eventLogId = eventLogId;
        }
    }

    /** Payload problems the sender must fix: answered with 400 and never logged. */
    public class InvalidPayloadException extends Exception {}

    /** Validated content of one event delivery. */
    private class NucleusEvent {
        String rawBody;
        String eventType;
        String envelopeId;
        Datetime envelopeTime;
        String messageEventId;
        Map<String, Object> payload;
        String eventKey;
        // nucleus.uassistOrder.returned
        String fieldValue;
        Boolean returnedValue;
        Datetime eventTimestamp;
    }

    /** One order reference of a message event, resolved to a record and a record link. */
    private class OrderRef {
        String nucleusId;
        Id recordId;
        String url;
    }

    // ------------------------------------------------------------------ entry point

    public static Result handle(String body) {
        NucleusEvent event;
        try {
            event = parse(body);
        } catch (InvalidPayloadException e) {
            return new Result(400, OUTCOME_INVALID, e.getMessage(), null);
        } catch (Exception e) {
            // Any other parsing problem (for example a numeric overflow) is also a bad payload.
            return new Result(400, OUTCOME_INVALID, 'Invalid payload: ' + e.getMessage(), null);
        }

        Savepoint sp = Database.setSavepoint();
        try {
            // An existing row is locked: a concurrent redelivery of a Failed / Order Not Found row waits here
            // until this transaction ends. A first delivery has no row to lock, so claim() inserts it.
            List<Nucleus_Event__c> existing = [
                SELECT Id, Status__c FROM Nucleus_Event__c
                WHERE Event_Key__c = :event.eventKey
                WITH SYSTEM_MODE
                LIMIT 1 FOR UPDATE
            ];
            if (!existing.isEmpty() && TERMINAL_STATUSES.contains(existing[0].Status__c)) {
                return new Result(200, OUTCOME_DUPLICATE,
                    'Event ' + event.eventKey + ' was already processed (' + existing[0].Status__c + ').',
                    existing[0].Id);
            }
            if (existing.isEmpty()) {
                Result concurrentResult = claim(event);
                if (concurrentResult != null) {
                    return concurrentResult;
                }
            }
            if (event.eventType == EVENT_ORDER_RETURNED) {
                return processReturned(event);
            }
            return processMessage(event);
        } catch (Exception e) {
            // Includes any DUPLICATE_VALUE raised by other DML (for example order automation): that is a
            // processing failure to retry and diagnose, never a redelivery.
            Database.rollback(sp);
            return fail(event, e);
        }
    }

    // ------------------------------------------------------------------ parsing and validation

    private static NucleusEvent parse(String body) {
        if (String.isBlank(body)) {
            throw new InvalidPayloadException('Empty request body.');
        }
        Object root;
        try {
            root = JSON.deserializeUntyped(body);
        } catch (JSONException e) {
            throw new InvalidPayloadException('Malformed JSON: ' + e.getMessage());
        }
        if (!(root instanceof Map<String, Object>)) {
            throw new InvalidPayloadException('The body must be a JSON object.');
        }
        Map<String, Object> detail = (Map<String, Object>) root;
        // A full EventBridge event carries the Nucleus envelope in "detail".
        if (detail.get('detail') instanceof Map<String, Object>) {
            detail = (Map<String, Object>) detail.get('detail');
        }

        NucleusEvent event = new NucleusEvent();
        event.rawBody = body;
        event.eventType = asString(detail.get('eventType'));
        event.envelopeId = asString(detail.get('id'));
        event.envelopeTime = epochToDatetime(detail.get('timestamp'));
        if (String.isBlank(event.eventType)) {
            throw new InvalidPayloadException('Missing eventType.');
        }
        // equals() is case-sensitive (Apex == is not), matching the case-sensitive Event_Key__c.
        if (!event.eventType.equals(EVENT_MESSAGE_CREATED) && !event.eventType.equals(EVENT_ORDER_RETURNED)) {
            throw new InvalidPayloadException('Unsupported eventType: ' + event.eventType);
        }
        if (!(detail.get('payload') instanceof Map<String, Object>)) {
            throw new InvalidPayloadException('Missing payload.');
        }
        event.payload = (Map<String, Object>) detail.get('payload');
        event.messageEventId = asString(event.payload.get('messageEventId'));
        if (String.isBlank(event.messageEventId)) {
            throw new InvalidPayloadException('Missing payload.messageEventId.');
        }
        event.eventKey = event.eventType + '|' + event.messageEventId;
        if (event.eventKey.length() > Nucleus_Event__c.Event_Key__c.getDescribe().getLength()) {
            throw new InvalidPayloadException('payload.messageEventId is too long.');
        }

        if (event.eventType == EVENT_ORDER_RETURNED) {
            validateReturned(event);
        } else {
            validateMessage(event);
        }
        return event;
    }

    private static void validateReturned(NucleusEvent event) {
        Map<String, Object> payload = event.payload;
        if (asString(payload.get('fieldName')) != RETURNED_FIELD_NAME) {
            throw new InvalidPayloadException('payload.fieldName must be ' + RETURNED_FIELD_NAME + '.');
        }
        event.fieldValue = asString(payload.get('fieldValue'));
        if (String.isBlank(event.fieldValue)) {
            throw new InvalidPayloadException('Missing payload.fieldValue.');
        }
        Object returnedValue = payload.get('uassistReturned__c');
        if (!(returnedValue instanceof Boolean)) {
            throw new InvalidPayloadException('payload.uassistReturned__c must be a boolean.');
        }
        event.returnedValue = (Boolean) returnedValue;
        event.eventTimestamp = parseIso8601(asString(payload.get('eventTimestamp')));
        if (event.eventTimestamp == null) {
            throw new InvalidPayloadException('payload.eventTimestamp must be an ISO-8601 date-time.');
        }
    }

    private static void validateMessage(NucleusEvent event) {
        if (String.isBlank(asString(event.payload.get('emailHeader')))) {
            throw new InvalidPayloadException('Missing payload.emailHeader.');
        }
        List<String> to = recipients(asString(event.payload.get('receiverEmail')));
        if (to.isEmpty()) {
            throw new InvalidPayloadException('Missing payload.receiverEmail.');
        }
        for (String address : to) {
            if (!EMAIL_ADDRESS.matcher(address).matches()) {
                throw new InvalidPayloadException('payload.receiverEmail contains an invalid address: ' + address);
            }
        }
    }

    // ------------------------------------------------------------------ nucleus.uassistOrder.returned

    private static Result processReturned(NucleusEvent event) {
        Nucleus_Event__c log = newLog(event);
        log.Field_Value__c = truncate(event.fieldValue, Nucleus_Event__c.Field_Value__c);
        log.uAssist_Returned__c = event.returnedValue;
        log.Event_Timestamp__c = event.eventTimestamp;

        List<uLab_Order__c> orders = [
            SELECT Id, uassistReturned__c, uassistReturnedAt__c
            FROM uLab_Order__c
            WHERE orderId__c = :event.fieldValue
            WITH SYSTEM_MODE
            LIMIT 2
            FOR UPDATE
        ];
        if (orders.isEmpty()) {
            log.Status__c = STATUS_ORDER_NOT_FOUND;
            log.Status_Detail__c = 'No uLab_Order__c with orderId__c = ' + event.fieldValue + '.';
            upsertLog(log);
            // 409 (not 404): EventBridge API destinations retry 409, so the event is applied once the order syncs.
            return new Result(409, OUTCOME_ORDER_NOT_FOUND, log.Status_Detail__c, log.Id);
        }
        if (orders.size() > 1) {
            log.Status__c = STATUS_FAILED;
            log.Status_Detail__c = 'More than one uLab_Order__c with orderId__c = ' + event.fieldValue + '.';
            upsertLog(log);
            return new Result(422, OUTCOME_AMBIGUOUS, log.Status_Detail__c, log.Id);
        }

        uLab_Order__c target = orders[0];
        log.Returned_Order__c = target.Id;
        if (target.uassistReturnedAt__c != null && event.eventTimestamp < target.uassistReturnedAt__c) {
            log.Status__c = STATUS_STALE;
            log.Status_Detail__c = 'eventTimestamp ' + event.eventTimestamp.formatGmt('yyyy-MM-dd\'T\'HH:mm:ss\'Z\'')
                + ' is older than the applied ' + target.uassistReturnedAt__c.formatGmt('yyyy-MM-dd\'T\'HH:mm:ss\'Z\'') + '.';
            upsertLog(log);
            return new Result(200, OUTCOME_STALE, log.Status_Detail__c, log.Id);
        }

        testHookBeforeOrderUpdate();
        target.uassistReturned__c = event.returnedValue;
        target.uassistReturnedAt__c = event.eventTimestamp;
        Database.update(target, true, AccessLevel.SYSTEM_MODE);
        log.Status__c = STATUS_PROCESSED;
        upsertLog(log);
        return new Result(200, OUTCOME_PROCESSED,
            'uassistReturned__c = ' + event.returnedValue + ' on order ' + target.Id + '.', log.Id);
    }

    // ------------------------------------------------------------------ nucleus.message.created

    private static Result processMessage(NucleusEvent event) {
        Map<String, Object> payload = event.payload;
        List<String> notes = new List<String>();
        Nucleus_Event__c log = newLog(event);
        log.Event_Timestamp__c = event.envelopeTime;
        log.Email_Header__c = truncate(asString(payload.get('emailHeader')), Nucleus_Event__c.Email_Header__c);
        log.Sender_Name__c = truncate(asString(payload.get('senderName')), Nucleus_Event__c.Sender_Name__c);
        log.Sender_Email__c = truncate(asString(payload.get('senderEmail')), Nucleus_Event__c.Sender_Email__c);
        log.Sender_Role__c = truncate(asString(payload.get('senderRole')), Nucleus_Event__c.Sender_Role__c);
        log.Receiver_Team__c = truncate(asString(payload.get('receiverTeam')), Nucleus_Event__c.Receiver_Team__c);
        log.Receiver_Email__c = truncate(asString(payload.get('receiverEmail')), Nucleus_Event__c.Receiver_Email__c);
        log.Message_Subject__c = truncate(asString(payload.get('messageSubject')), Nucleus_Event__c.Message_Subject__c);
        log.Message_Body__c = truncate(asString(payload.get('messageBody')), Nucleus_Event__c.Message_Body__c);

        OrderRef uassist = resolveOrder('uAssist', asString(payload.get('sfdcuAssistOrderId')),
            asString(payload.get('uassistOrderId')), notes);
        OrderRef aligner = resolveOrder('aligner', asString(payload.get('sfdcAlignerOrderId')),
            asString(payload.get('alignerOrderId')), notes);
        log.uAssist_Order__c = uassist.recordId;
        log.uAssist_Order_Url__c = uassist.url;
        log.uAssist_Order_Nucleus_Id__c = truncate(uassist.nucleusId, Nucleus_Event__c.uAssist_Order_Nucleus_Id__c);
        log.Aligner_Order__c = aligner.recordId;
        log.Aligner_Order_Url__c = aligner.url;
        log.Aligner_Order_Nucleus_Id__c = truncate(aligner.nucleusId, Nucleus_Event__c.Aligner_Order_Nucleus_Id__c);

        String clinicalUrl = asString(payload.get('clinicalViewUrl'));
        if (String.isBlank(clinicalUrl)) {
            log.Clinical_View_Url__c = null;
        } else if (SAFE_HTTPS_URL.matcher(clinicalUrl).matches()
                && clinicalUrl.length() <= Nucleus_Event__c.Clinical_View_Url__c.getDescribe().getLength()) {
            log.Clinical_View_Url__c = clinicalUrl;
        } else {
            log.Clinical_View_Url__c = null;
            notes.add('clinicalViewUrl ignored: only https:// links are allowed.');
        }

        String senderEmail = asString(payload.get('senderEmail'));
        if (String.isNotBlank(senderEmail) && !EMAIL_ADDRESS.matcher(senderEmail).matches()) {
            notes.add('senderEmail "' + senderEmail + '" is not a valid email address; sent without Reply-To.');
            senderEmail = null;
        }
        Id oweaId = orgWideEmailAddressId(notes);
        log.Status__c = STATUS_PROCESSED;
        log.Status_Detail__c = notes.isEmpty() ? null : truncate(String.join(notes, '\n'), Nucleus_Event__c.Status_Detail__c);
        upsertLog(log);

        Messaging.SingleEmailMessage rendered = Messaging.renderStoredEmailTemplate(templateId(), null, log.Id);
        Messaging.SingleEmailMessage mail = new Messaging.SingleEmailMessage();
        mail.setToAddresses(recipients(asString(payload.get('receiverEmail'))));
        mail.setSubject(rendered.getSubject());
        mail.setHtmlBody(rendered.getHtmlBody());
        if (rendered.getPlainTextBody() != null) {
            mail.setPlainTextBody(rendered.getPlainTextBody());
        }
        if (String.isNotBlank(senderEmail)) {
            mail.setReplyTo(senderEmail);
        }
        if (oweaId != null) {
            mail.setOrgWideEmailAddressId(oweaId);
        }
        mail.setSaveAsActivity(false);
        if (Test.isRunningTest() && simulateSendFailure) {
            throw new EmailException('Simulated send failure.');
        }
        sentEmails.add(mail);
        Messaging.sendEmail(new List<Messaging.SingleEmailMessage>{ mail }, true);

        return new Result(200, OUTCOME_PROCESSED,
            'Email sent to ' + String.join(mail.getToAddresses(), ', ') + '.', log.Id);
    }

    /**
     * SFDC id first (when it is an existing uLab_Order__c), then orderId__c = Nucleus id. When neither
     * resolves but the SFDC id has the uLab_Order__c id format, the link is still built from it.
     */
    private static OrderRef resolveOrder(String label, String sfdcId, String nucleusId, List<String> notes) {
        OrderRef ref = new OrderRef();
        ref.nucleusId = nucleusId;
        Id candidate = toOrderId(sfdcId);
        if (String.isNotBlank(sfdcId) && candidate == null) {
            notes.add(label + ' order: "' + sfdcId + '" is not a uLab_Order__c id.');
        }
        if (candidate != null) {
            List<uLab_Order__c> byId = [SELECT Id FROM uLab_Order__c WHERE Id = :candidate WITH SYSTEM_MODE LIMIT 1];
            if (!byId.isEmpty()) {
                ref.recordId = byId[0].Id;
            }
        }
        if (ref.recordId == null && String.isNotBlank(nucleusId)) {
            List<uLab_Order__c> byNucleusId = [
                SELECT Id FROM uLab_Order__c WHERE orderId__c = :nucleusId WITH SYSTEM_MODE LIMIT 2
            ];
            if (byNucleusId.size() == 1) {
                ref.recordId = byNucleusId[0].Id;
            } else if (byNucleusId.size() > 1) {
                notes.add(label + ' order: more than one uLab_Order__c with orderId__c = ' + nucleusId + '.');
            }
        }
        Id linkId = ref.recordId != null ? ref.recordId : candidate;
        if (linkId != null) {
            ref.url = URL.getOrgDomainUrl().toExternalForm() + '/lightning/r/uLab_Order__c/' + linkId + '/view';
        }
        if (ref.recordId == null && (String.isNotBlank(sfdcId) || String.isNotBlank(nucleusId))) {
            notes.add(label + ' order not found in SFDC (sfdc id: ' + sfdcId + ', orderId__c: ' + nucleusId + ').');
        }
        return ref;
    }

    private static Id toOrderId(String value) {
        if (String.isBlank(value)) {
            return null;
        }
        try {
            Id candidate = Id.valueOf(value);
            return candidate.getSObjectType() == uLab_Order__c.SObjectType ? candidate : null;
        } catch (Exception e) {
            return null;
        }
    }

    private static Id templateId() {
        Nucleus_Event_Setting__mdt setting = Nucleus_Event_Setting__mdt.getInstance(SETTING_NAME);
        String developerName = setting == null ? null : setting.Email_Template__c;
        List<EmailTemplate> templates = [
            SELECT Id FROM EmailTemplate WHERE DeveloperName = :developerName WITH SYSTEM_MODE LIMIT 1
        ];
        if (templates.isEmpty()) {
            throw new NucleusConfigurationException(
                'Email template "' + developerName + '" from Nucleus_Event_Setting__mdt.' + SETTING_NAME + ' not found.');
        }
        return templates[0].Id;
    }

    private static Id orgWideEmailAddressId(List<String> notes) {
        Nucleus_Event_Setting__mdt setting = Nucleus_Event_Setting__mdt.getInstance(SETTING_NAME);
        String address = setting == null ? null : setting.Org_Wide_Email_Address__c;
        if (String.isBlank(address)) {
            notes.add('No Org-Wide Email Address configured; sent from the running user.');
            return null;
        }
        List<OrgWideEmailAddress> owea = [
            SELECT Id FROM OrgWideEmailAddress WHERE Address = :address WITH SYSTEM_MODE LIMIT 1
        ];
        if (owea.isEmpty()) {
            notes.add('Org-Wide Email Address ' + address + ' not found; sent from the running user.');
            return null;
        }
        return owea[0].Id;
    }

    public class NucleusConfigurationException extends Exception {}

    // ------------------------------------------------------------------ log helpers

    private static Nucleus_Event__c newLog(NucleusEvent event) {
        return new Nucleus_Event__c(
            Event_Key__c = event.eventKey,
            Event_Type__c = truncate(event.eventType, Nucleus_Event__c.Event_Type__c),
            Message_Event_Id__c = truncate(event.messageEventId, Nucleus_Event__c.Message_Event_Id__c),
            Envelope_Id__c = truncate(event.envelopeId, Nucleus_Event__c.Envelope_Id__c),
            Raw_Payload__c = truncate(event.rawBody, Nucleus_Event__c.Raw_Payload__c)
        );
    }

    private static void upsertLog(Nucleus_Event__c log) {
        Database.upsert(log, Nucleus_Event__c.Event_Key__c, true, AccessLevel.SYSTEM_MODE);
    }

    /**
     * After a rollback: records the failure on the event's log row so the redelivery is processed again.
     * A concurrent delivery may have committed a terminal row meanwhile; it is never overwritten.
     */
    private static Result fail(NucleusEvent event, Exception e) {
        String detail = e.getTypeName() + ': ' + e.getMessage();
        Id logId;
        try {
            List<Nucleus_Event__c> current = [
                SELECT Id, Status__c FROM Nucleus_Event__c
                WHERE Event_Key__c = :event.eventKey
                WITH SYSTEM_MODE
                LIMIT 1 FOR UPDATE
            ];
            if (!current.isEmpty() && TERMINAL_STATUSES.contains(current[0].Status__c)) {
                return new Result(200, OUTCOME_DUPLICATE,
                    'Event ' + event.eventKey + ' was processed by a concurrent delivery (' + current[0].Status__c + ').',
                    current[0].Id);
            }
            Nucleus_Event__c log = newLog(event);
            log.Status__c = STATUS_FAILED;
            log.Status_Detail__c = truncate(detail + '\n' + e.getStackTraceString(), Nucleus_Event__c.Status_Detail__c);
            upsertLog(log);
            logId = log.Id;
        } catch (Exception logError) {
            detail += ' (log not written: ' + logError.getMessage() + ')';
        }
        return new Result(500, OUTCOME_ERROR, detail, logId);
    }

    /**
     * Inserts (never upserts) the event's log row before any side effect. When another delivery of the same
     * event committed its row after this one found none, the unique Event_Key__c rejects the insert:
     * a terminal row is a duplicate (200); otherwise the other delivery failed or is pending, so the sender
     * retries (409). Returns null when this delivery owns the key.
     */
    private static Result claim(NucleusEvent event) {
        testHookBeforeClaim(event);
        Nucleus_Event__c claimRow = newLog(event);
        // Only committed together with the final status; a rollback removes it.
        claimRow.Status__c = STATUS_FAILED;
        try {
            Database.insert(claimRow, true, AccessLevel.SYSTEM_MODE);
            return null;
        } catch (DmlException e) {
            if (!isDuplicateKey(e)) {
                throw e;
            }
        }
        List<Nucleus_Event__c> current = [
            SELECT Id, Status__c FROM Nucleus_Event__c
            WHERE Event_Key__c = :event.eventKey
            WITH SYSTEM_MODE
            LIMIT 1 FOR UPDATE
        ];
        if (!current.isEmpty() && TERMINAL_STATUSES.contains(current[0].Status__c)) {
            return new Result(200, OUTCOME_DUPLICATE,
                'Event ' + event.eventKey + ' was processed by a concurrent delivery (' + current[0].Status__c + ').',
                current[0].Id);
        }
        return new Result(409, OUTCOME_CONCURRENT,
            'Event ' + event.eventKey + ' was received by a concurrent delivery that did not complete; retry.',
            current.isEmpty() ? null : current[0].Id);
    }

    // ------------------------------------------------------------------ test hooks (no-ops outside tests)

    /** Commits the row of a simulated concurrent delivery (see simulateConcurrentCommitStatus). */
    private static void testHookBeforeClaim(NucleusEvent event) {
        if (!Test.isRunningTest() || simulateConcurrentCommitStatus == null) {
            return;
        }
        Nucleus_Event__c concurrent = newLog(event);
        concurrent.Status__c = simulateConcurrentCommitStatus;
        Database.insert(concurrent, true, AccessLevel.SYSTEM_MODE);
    }

    /** Raises an unrelated DUPLICATE_VALUE DmlException (see simulateUnrelatedDuplicateValue). */
    private static void testHookBeforeOrderUpdate() {
        if (!Test.isRunningTest() || !simulateUnrelatedDuplicateValue) {
            return;
        }
        Database.insert(new List<Nucleus_Event__c>{
            new Nucleus_Event__c(Event_Key__c = 'test|unrelated-duplicate', Status__c = STATUS_FAILED),
            new Nucleus_Event__c(Event_Key__c = 'test|unrelated-duplicate', Status__c = STATUS_FAILED)
        }, true, AccessLevel.SYSTEM_MODE);
    }

    /** Only used around the claim insert, where Event_Key__c is the only unique field written. */
    private static Boolean isDuplicateKey(DmlException e) {
        for (Integer i = 0; i < e.getNumDml(); i++) {
            StatusCode code = e.getDmlType(i);
            if (code == StatusCode.DUPLICATE_VALUE || code == StatusCode.DUPLICATE_EXTERNAL_ID) {
                return true;
            }
        }
        return false;
    }

    // ------------------------------------------------------------------ value helpers

    private static List<String> recipients(String value) {
        List<String> result = new List<String>();
        if (String.isBlank(value)) {
            return result;
        }
        for (String part : value.split('[,;]')) {
            if (String.isNotBlank(part)) {
                result.add(part.trim());
            }
        }
        return result;
    }

    private static String asString(Object value) {
        if (value == null) {
            return null;
        }
        if (value instanceof String) {
            return ((String) value).trim();
        }
        if (value instanceof Integer || value instanceof Long) {
            return String.valueOf(value);
        }
        if (value instanceof Decimal) {
            return ((Decimal) value).stripTrailingZeros().toPlainString();
        }
        return String.valueOf(value);
    }

    private static String truncate(String value, Schema.SObjectField field) {
        if (value == null) {
            return null;
        }
        Integer max = field.getDescribe().getLength();
        return value.length() > max ? value.left(max) : value;
    }

    /**
     * Envelope timestamp: epoch seconds (as documented), or epoch milliseconds when the value is too large to
     * be seconds. Values outside what a Date/Time field stores are rejected instead of failing the log upsert.
     */
    private static Datetime epochToDatetime(Object value) {
        if (!(value instanceof Integer || value instanceof Long || value instanceof Decimal)) {
            return null;
        }
        Long raw = Long.valueOf(asString(value).substringBefore('.'));
        Long millis = raw >= MILLIS_THRESHOLD ? raw : raw * 1000L;
        if (raw < 0 || millis > MAX_EPOCH_MILLIS) {
            throw new InvalidPayloadException(
                'timestamp must be epoch seconds or milliseconds within the supported date range.');
        }
        return Datetime.newInstance(millis);
    }

    /** Parses yyyy-MM-ddTHH:mm:ss[.fff](Z|+hh:mm|+hhmm); null when the value is not a valid date-time. */
    private static Datetime parseIso8601(String value) {
        if (String.isBlank(value)) {
            return null;
        }
        Matcher m = ISO_8601.matcher(value);
        if (!m.matches()) {
            return null;
        }
        Integer year = Integer.valueOf(m.group(1));
        Integer month = Integer.valueOf(m.group(2));
        Integer day = Integer.valueOf(m.group(3));
        Integer hour = Integer.valueOf(m.group(4));
        Integer minute = Integer.valueOf(m.group(5));
        Integer second = Integer.valueOf(m.group(6));
        if (month < 1 || month > 12 || day < 1 || day > Date.daysInMonth(year, month)
                || hour > 23 || minute > 59 || second > 59) {
            return null;
        }
        // Fractional seconds (group 7) are ignored: Date/Time fields are compared at second precision.
        Datetime result = Datetime.newInstanceGmt(year, month, day, hour, minute, second);
        String zone = m.group(8);
        if (zone != 'Z') {
            String digits = zone.substring(1).remove(':');
            Integer offsetMinutes = Integer.valueOf(digits.left(2)) * 60 + Integer.valueOf(digits.right(2));
            // Local time = UTC + offset, so UTC = local - offset.
            result = result.addMinutes(zone.startsWith('+') ? -offsetMinutes : offsetMinutes);
        }
        return result;
    }
}
