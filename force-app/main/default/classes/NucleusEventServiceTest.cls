/**
 * UDC-5952 / UDC-6008 / UDC-5953: tests for POST /services/apexrest/nucleus/events.
 * Every scenario goes through the public REST interface (RestContext + NucleusEventResource).
 */
@isTest
private class NucleusEventServiceTest {

    private static final String MESSAGE_CREATED = 'nucleus.message.created';
    private static final String RETURNED = 'nucleus.uassistOrder.returned';

    // Nucleus ids from the jira samples (S12).
    private static final String UASSIST_NUCLEUS_ID = '1346197';
    private static final String ALIGNER_NUCLEUS_ID = '1346217';
    private static final String RETURN_UASSIST_NUCLEUS_ID = '1346219';
    private static final String RETURN_ALIGNER_NUCLEUS_ID = '1346223';

    private static final String CLINICAL_URL = 'https://qa.udesign.cloud/clinical/patient/90288/case/642575/treat';
    private static final String UASSIST_GROUP = 'uassist@mailinator.com';
    private static final String CRB_GROUP = 'crb@mailinator.com';
    private static final String SENDER_EMAIL = 'sqacm@ulabsystems.com';
    private static final String OWEA_ADDRESS = 'support@ulabsystems.com';

    @TestSetup
    static void setupData() {
        Account acc = ULabOrderTestDataFactory.createAccount(true);
        uLab_Case__c caseRec = ULabOrderTestDataFactory.createCase(acc.Id, true);
        List<uLab_Order__c> orders = ULabOrderTestDataFactory.createOrders(4, caseRec.Id, 'In Progress', null, false);
        orders[0].orderId__c = UASSIST_NUCLEUS_ID;
        orders[1].orderId__c = ALIGNER_NUCLEUS_ID;
        orders[2].orderId__c = RETURN_UASSIST_NUCLEUS_ID;
        orders[3].orderId__c = RETURN_ALIGNER_NUCLEUS_ID;
        insert orders;
    }

    // ---------------------------------------------------------------- helpers

    private class Response {
        Integer statusCode;
        String outcome;
        String message;
        String eventLogId;
    }

    private static Response post(String body) {
        RestRequest req = new RestRequest();
        req.requestURI = '/services/apexrest/nucleus/events';
        req.httpMethod = 'POST';
        req.addHeader('Content-Type', 'application/json');
        req.requestBody = body == null ? null : Blob.valueOf(body);
        RestResponse res = new RestResponse();
        RestContext.request = req;
        RestContext.response = res;

        NucleusEventResource.receive();

        Response r = new Response();
        r.statusCode = res.statusCode;
        Map<String, Object> json = (Map<String, Object>) JSON.deserializeUntyped(res.responseBody.toString());
        r.outcome = (String) json.get('outcome');
        r.message = (String) json.get('message');
        r.eventLogId = (String) json.get('eventLogId');
        return r;
    }

    private static Response post(Map<String, Object> detail) {
        return post(JSON.serialize(detail));
    }

    private static Map<String, Object> envelope(String eventType, Map<String, Object> payload) {
        return new Map<String, Object>{
            'id' => String.valueOf(Crypto.getRandomLong()),
            'timestamp' => 1764150000,
            'eventType' => eventType,
            'source' => 'nucleus-platform',
            'message' => eventType,
            'userContext' => new Map<String, Object>{ 'userId' => '1', 'orgId' => '2' },
            'payload' => payload,
            'priority' => 1
        };
    }

    private static Map<String, Object> messagePayload(String messageEventId, String header, String receiverEmail) {
        return new Map<String, Object>{
            'messageEventId' => messageEventId,
            'emailHeader' => header,
            'senderName' => 'SQA CM',
            'senderEmail' => SENDER_EMAIL,
            'senderRole' => 'CRB Team',
            'receiverTeam' => 'uAssist Team',
            'receiverEmail' => receiverEmail,
            'messageSubject' => '',
            'messageBody' => 'test message from local to test the notification- to uassist from crb',
            'uassistOrderId' => Integer.valueOf(UASSIST_NUCLEUS_ID),
            'sfdcuAssistOrderId' => (String) orderId(UASSIST_NUCLEUS_ID),
            'alignerOrderId' => Integer.valueOf(ALIGNER_NUCLEUS_ID),
            'sfdcAlignerOrderId' => (String) orderId(ALIGNER_NUCLEUS_ID),
            'clinicalViewUrl' => CLINICAL_URL
        };
    }

    private static Map<String, Object> returnedPayload(String nucleusOrderId, Boolean returned, String isoTimestamp) {
        return new Map<String, Object>{
            'messageEventId' => nucleusOrderId + ':' + (returned ? '1' : '0') + ':' + isoTimestamp,
            'fieldName' => 'orderId__c',
            'fieldValue' => nucleusOrderId,
            'uassistReturned__c' => returned,
            'eventTimestamp' => isoTimestamp
        };
    }

    private static Id orderId(String nucleusId) {
        return [SELECT Id FROM uLab_Order__c WHERE orderId__c = :nucleusId LIMIT 1].Id;
    }

    private static uLab_Order__c order(String nucleusId) {
        return [
            SELECT Id, uassistReturned__c, uassistReturnedAt__c
            FROM uLab_Order__c WHERE orderId__c = :nucleusId WITH SYSTEM_MODE LIMIT 1
        ];
    }

    // Apex API 67.0 runs database operations in user mode by default; the new fields have no FLS for
    // the test user until the permission set is assigned, so test-side reads and writes use system mode.
    private static void updateAsSystem(List<uLab_Order__c> orders) {
        Database.update(orders, true, AccessLevel.SYSTEM_MODE);
    }

    private static String recordLink(Id recordId) {
        return URL.getOrgDomainUrl().toExternalForm() + '/lightning/r/uLab_Order__c/' + recordId + '/view';
    }

    private static List<Nucleus_Event__c> logs() {
        return [
            SELECT Id, Event_Key__c, Status__c, Status_Detail__c, Event_Type__c, Message_Event_Id__c,
                   Returned_Order__c, Field_Value__c, uAssist_Returned__c, Event_Timestamp__c,
                   uAssist_Order__c, Aligner_Order__c, uAssist_Order_Url__c, Aligner_Order_Url__c,
                   Clinical_View_Url__c, Email_Header__c, Receiver_Email__c, Sender_Email__c
            FROM Nucleus_Event__c WITH SYSTEM_MODE ORDER BY CreatedDate, Id
        ];
    }

    private static Messaging.SingleEmailMessage onlyEmail() {
        Assert.areEqual(1, NucleusEventService.sentEmails.size(), 'Exactly one email expected');
        return NucleusEventService.sentEmails[0];
    }

    private static void assertInvalid(Object body, String reason) {
        Response r = body instanceof String || body == null ? post((String) body) : post((Map<String, Object>) body);
        Assert.areEqual(400, r.statusCode, reason + ': status code');
        Assert.areEqual('invalid', r.outcome, reason + ': outcome');
        Assert.isNull(r.eventLogId, reason + ': no log id');
        Assert.areEqual(0, [SELECT COUNT() FROM Nucleus_Event__c], reason + ': no log row');
        Assert.areEqual(0, NucleusEventService.sentEmails.size(), reason + ': no email');
    }

    // ------------------------------------------------- S10: message events

    @isTest
    static void crbMessageToUassistTeam_emailsGroupAddressWithHeader() {
        Id uassistId = orderId(UASSIST_NUCLEUS_ID);
        Id alignerId = orderId(ALIGNER_NUCLEUS_ID);
        Id oweaId = [SELECT Id FROM OrgWideEmailAddress WHERE Address = :OWEA_ADDRESS LIMIT 1].Id;

        Response r = post(envelope(MESSAGE_CREATED,
            messagePayload('30995', 'Message from Communication System', UASSIST_GROUP)));

        Assert.areEqual(200, r.statusCode, r.message);
        Assert.areEqual('processed', r.outcome, r.message);
        Assert.areEqual(1, Limits.getEmailInvocations(), 'One sendEmail call');
        Messaging.SingleEmailMessage mail = onlyEmail();
        Assert.areEqual(new List<String>{ UASSIST_GROUP }, mail.getToAddresses());
        Assert.areEqual('Message from Communication System', mail.getSubject());
        Assert.areEqual(SENDER_EMAIL, mail.getReplyTo());
        Assert.areEqual(oweaId, mail.getOrgWideEmailAddressId());
        Assert.isFalse(mail.getSaveAsActivity(), 'No activity');

        String html = mail.getHtmlBody();
        Assert.isTrue(html.contains('SQA CM'), 'Sender name: ' + html);
        Assert.isTrue(html.contains('CRB Team'), 'Sender role: ' + html);
        Assert.isTrue(html.contains('uAssist Team'), 'Receiver team: ' + html);
        Assert.isTrue(html.contains('test message from local to test the notification- to uassist from crb'), 'Body: ' + html);
        // The email's order links and clinical view link open the right records.
        Assert.isTrue(html.contains('href="' + recordLink(uassistId) + '"'), 'uAssist order link: ' + html);
        Assert.isTrue(html.contains('href="' + recordLink(alignerId) + '"'), 'Aligner order link: ' + html);
        Assert.isTrue(html.contains('href="' + CLINICAL_URL + '"'), 'Clinical view link: ' + html);

        List<Nucleus_Event__c> rows = logs();
        Assert.areEqual(1, rows.size());
        Nucleus_Event__c log = rows[0];
        Assert.areEqual(r.eventLogId, (String) log.Id);
        Assert.areEqual('Processed', log.Status__c);
        Assert.areEqual(MESSAGE_CREATED + '|30995', log.Event_Key__c);
        Assert.areEqual(uassistId, log.uAssist_Order__c);
        Assert.areEqual(alignerId, log.Aligner_Order__c);
        Assert.areEqual(recordLink(uassistId), log.uAssist_Order_Url__c);
        Assert.areEqual(recordLink(alignerId), log.Aligner_Order_Url__c);
        Assert.areEqual(CLINICAL_URL, log.Clinical_View_Url__c);
    }

    @isTest
    static void reply_goesToOriginalSenderOwnEmail() {
        Map<String, Object> payload = messagePayload('31001', 'Message from Communication System', 'original.sender@ulabsystems.com');
        payload.put('senderRole', 'uAssist Team');
        payload.put('receiverTeam', 'CRB Team');

        Response r = post(envelope(MESSAGE_CREATED, payload));

        Assert.areEqual(200, r.statusCode, r.message);
        Assert.areEqual(new List<String>{ 'original.sender@ulabsystems.com' }, onlyEmail().getToAddresses());
    }

    @isTest
    static void receiverEmailList_isSplitOnCommaAndSemicolon() {
        Response r = post(envelope(MESSAGE_CREATED,
            messagePayload('31002', 'Message from Communication System', ' a@mailinator.com, b@mailinator.com;c@mailinator.com ')));

        Assert.areEqual(200, r.statusCode, r.message);
        Assert.areEqual(new List<String>{ 'a@mailinator.com', 'b@mailinator.com', 'c@mailinator.com' },
            onlyEmail().getToAddresses());
    }

    @isTest
    static void noSenderEmail_sendsWithoutReplyTo() {
        Map<String, Object> payload = messagePayload('31003', 'Message from Communication System', UASSIST_GROUP);
        payload.put('senderEmail', '');
        payload.put('clinicalViewUrl', '');
        payload.put('messageSubject', null);

        Response r = post(envelope(MESSAGE_CREATED, payload));

        Assert.areEqual(200, r.statusCode, r.message);
        Assert.isNull(onlyEmail().getReplyTo(), 'No Reply-To without senderEmail');
        Nucleus_Event__c log = logs()[0];
        Assert.isNull(log.Clinical_View_Url__c, 'Empty clinicalViewUrl is optional');
        Assert.isNull(log.Status_Detail__c, 'Empty optional fields are not problems: ' + log.Status_Detail__c);
    }

    @isTest
    static void malformedSenderEmail_sendsWithoutReplyTo_andNotesIt() {
        Map<String, Object> payload = messagePayload('31004', 'Message from Communication System', UASSIST_GROUP);
        payload.put('senderEmail', 'not-an-email');

        Response r = post(envelope(MESSAGE_CREATED, payload));

        Assert.areEqual(200, r.statusCode, r.message);
        Assert.isNull(onlyEmail().getReplyTo(), 'No Reply-To for a malformed senderEmail');
        Nucleus_Event__c log = logs()[0];
        Assert.areEqual('Processed', log.Status__c);
        Assert.isTrue(log.Status_Detail__c.contains('senderEmail'), 'Malformed senderEmail is noted: ' + log.Status_Detail__c);
    }

    // ------------------------------------------------- S10: return flows

    @isTest
    static void returnToUassist_setsTrueOnBothOrders_andReasonEmailsUassistTeam() {
        String ts = '2026-11-26T20:32:43+00:00';
        Datetime expected = Datetime.newInstanceGmt(2026, 11, 26, 20, 32, 43);

        Response first = post(envelope(RETURNED, returnedPayload(RETURN_UASSIST_NUCLEUS_ID, true, ts)));
        Response second = post(envelope(RETURNED, returnedPayload(RETURN_ALIGNER_NUCLEUS_ID, true, ts)));

        Assert.areEqual(200, first.statusCode, first.message);
        Assert.areEqual('processed', first.outcome);
        Assert.areEqual(200, second.statusCode, second.message);
        Assert.areEqual('processed', second.outcome);
        // A returned event never sends an email.
        Assert.areEqual(0, Limits.getEmailInvocations(), 'Returned events never email');
        Assert.areEqual(0, NucleusEventService.sentEmails.size(), 'Returned events never email');
        for (String nucleusId : new List<String>{ RETURN_UASSIST_NUCLEUS_ID, RETURN_ALIGNER_NUCLEUS_ID }) {
            uLab_Order__c o = order(nucleusId);
            Assert.isTrue(o.uassistReturned__c, 'uassistReturned__c on ' + nucleusId);
            Assert.areEqual(expected, o.uassistReturnedAt__c, 'uassistReturnedAt__c on ' + nucleusId);
        }
        Nucleus_Event__c log = [
            SELECT Status__c, Returned_Order__c, Field_Value__c, uAssist_Returned__c, Event_Timestamp__c
            FROM Nucleus_Event__c WHERE Id = :first.eventLogId WITH SYSTEM_MODE
        ];
        Assert.areEqual('Processed', log.Status__c);
        Assert.areEqual(orderId(RETURN_UASSIST_NUCLEUS_ID), log.Returned_Order__c);
        Assert.areEqual(RETURN_UASSIST_NUCLEUS_ID, log.Field_Value__c);
        Assert.isTrue(log.uAssist_Returned__c);
        Assert.areEqual(expected, log.Event_Timestamp__c);

        Map<String, Object> reason = messagePayload('31010', 'Case returned to uAssist', UASSIST_GROUP);
        reason.put('messageBody', 'Please review the attachments again');
        Response mailResponse = post(envelope(MESSAGE_CREATED, reason));

        Assert.areEqual(200, mailResponse.statusCode, mailResponse.message);
        Messaging.SingleEmailMessage mail = onlyEmail();
        Assert.areEqual('Case returned to uAssist', mail.getSubject());
        Assert.areEqual(new List<String>{ UASSIST_GROUP }, mail.getToAddresses());
        Assert.isTrue(mail.getHtmlBody().contains('Please review the attachments again'), mail.getHtmlBody());
    }

    @isTest
    static void returnToCrb_setsFalseOnBothOrders_andReasonEmailsCrbTeam() {
        Datetime earlier = Datetime.newInstanceGmt(2026, 11, 26, 20, 32, 43);
        List<uLab_Order__c> returnedOrders = [
            SELECT Id FROM uLab_Order__c WHERE orderId__c IN :new List<String>{ RETURN_UASSIST_NUCLEUS_ID, RETURN_ALIGNER_NUCLEUS_ID }
        ];
        for (uLab_Order__c o : returnedOrders) {
            o.uassistReturned__c = true;
            o.uassistReturnedAt__c = earlier;
        }
        updateAsSystem(returnedOrders);
        String ts = '2026-11-27T16:31:58+00:00';

        Response first = post(envelope(RETURNED, returnedPayload(RETURN_UASSIST_NUCLEUS_ID, false, ts)));
        Response second = post(envelope(RETURNED, returnedPayload(RETURN_ALIGNER_NUCLEUS_ID, false, ts)));

        Assert.areEqual('processed', first.outcome, first.message);
        Assert.areEqual('processed', second.outcome, second.message);
        Assert.areEqual(0, NucleusEventService.sentEmails.size(), 'Returned events never email');
        for (String nucleusId : new List<String>{ RETURN_UASSIST_NUCLEUS_ID, RETURN_ALIGNER_NUCLEUS_ID }) {
            uLab_Order__c o = order(nucleusId);
            Assert.isFalse(o.uassistReturned__c, 'uassistReturned__c on ' + nucleusId);
            Assert.areEqual(Datetime.newInstanceGmt(2026, 11, 27, 16, 31, 58), o.uassistReturnedAt__c);
        }

        Map<String, Object> reason = messagePayload('31011', 'Case returned to CRB', CRB_GROUP);
        reason.put('senderRole', 'uAssist Team');
        reason.put('receiverTeam', 'CRB Team');
        Response mailResponse = post(envelope(MESSAGE_CREATED, reason));

        Assert.areEqual(200, mailResponse.statusCode, mailResponse.message);
        Messaging.SingleEmailMessage mail = onlyEmail();
        Assert.areEqual('Case returned to CRB', mail.getSubject());
        Assert.areEqual(new List<String>{ CRB_GROUP }, mail.getToAddresses());
    }

    @isTest
    static void sampleReturnedPayload_inEventBridgeWrapper_isUnwrapped() {
        Map<String, Object> payload = (Map<String, Object>) JSON.deserializeUntyped(
            '{"messageEventId": "1346223:0:2026-11-27T16:31:58+00:00", "fieldName": "orderId__c", '
            + '"fieldValue": "1346223", "uassistReturned__c": false, "eventTimestamp": "2026-11-27T16:31:58+00:00"}');
        uLab_Order__c target = order(RETURN_ALIGNER_NUCLEUS_ID);
        target.uassistReturned__c = true;
        updateAsSystem(new List<uLab_Order__c>{ target });
        Map<String, Object> wrapper = new Map<String, Object>{
            'version' => '0',
            'id' => 'b5d0c1a2-0000-0000-0000-000000000000',
            'detail-type' => RETURNED,
            'source' => 'nucleus-platform',
            'detail' => envelope(RETURNED, payload)
        };

        Response r = post(wrapper);

        Assert.areEqual(200, r.statusCode, r.message);
        Assert.areEqual('processed', r.outcome, r.message);
        Assert.isFalse(order(RETURN_ALIGNER_NUCLEUS_ID).uassistReturned__c);
        Assert.areEqual(RETURNED + '|1346223:0:2026-11-27T16:31:58+00:00', logs()[0].Event_Key__c);
    }

    // ------------------------------------------------- S5: duplicates

    @isTest
    static void duplicateReturnedEvent_producesOneUpdate() {
        Map<String, Object> detail = envelope(RETURNED,
            returnedPayload(RETURN_UASSIST_NUCLEUS_ID, true, '2026-11-26T20:32:43+00:00'));

        Response first = post(detail);
        // Simulate a later manual change; a redelivery must not apply the event again.
        uLab_Order__c target = order(RETURN_UASSIST_NUCLEUS_ID);
        target.uassistReturned__c = false;
        updateAsSystem(new List<uLab_Order__c>{ target });
        detail.put('id', 'another-publish-id');
        Response second = post(detail);

        Assert.areEqual('processed', first.outcome, first.message);
        Assert.areEqual(200, second.statusCode, second.message);
        Assert.areEqual('duplicate', second.outcome, second.message);
        Assert.areEqual(first.eventLogId, second.eventLogId);
        Assert.isFalse(order(RETURN_UASSIST_NUCLEUS_ID).uassistReturned__c, 'Duplicate must not update again');
        Assert.areEqual(1, logs().size());
    }

    @isTest
    static void duplicateMessageEvent_producesOneEmail() {
        Map<String, Object> detail = envelope(MESSAGE_CREATED,
            messagePayload('30995', 'Message from Communication System', UASSIST_GROUP));

        Response first = post(detail);
        detail.put('id', 'retry-publish-id');
        Response second = post(detail);

        Assert.areEqual('processed', first.outcome, first.message);
        Assert.areEqual(200, second.statusCode);
        Assert.areEqual('duplicate', second.outcome, second.message);
        Assert.areEqual(1, Limits.getEmailInvocations(), 'Only one sendEmail call');
        Assert.areEqual(1, NucleusEventService.sentEmails.size(), 'Only one email');
        Assert.areEqual(1, logs().size());
    }

    @isTest
    static void sameMessageEventIdOnDifferentEventTypes_areNotDuplicates() {
        Map<String, Object> returnPayload = returnedPayload(RETURN_UASSIST_NUCLEUS_ID, true, '2026-11-26T20:32:43+00:00');
        returnPayload.put('messageEventId', '777');

        Response a = post(envelope(RETURNED, returnPayload));
        Response b = post(envelope(MESSAGE_CREATED, messagePayload('777', 'Message from Communication System', UASSIST_GROUP)));

        Assert.areEqual('processed', a.outcome, a.message);
        Assert.areEqual('processed', b.outcome, b.message);
        Assert.areEqual(2, logs().size());
    }

    // ------------------------------------------------- S6: order of returns

    @isTest
    static void olderReturnedEventAfterNewer_doesNotOverwrite() {
        Response newer = post(envelope(RETURNED,
            returnedPayload(RETURN_UASSIST_NUCLEUS_ID, true, '2026-11-27T16:31:58+00:00')));
        Response older = post(envelope(RETURNED,
            returnedPayload(RETURN_UASSIST_NUCLEUS_ID, false, '2026-11-26T20:32:43Z')));

        Assert.areEqual('processed', newer.outcome, newer.message);
        Assert.areEqual(200, older.statusCode, older.message);
        Assert.areEqual('stale_ignored', older.outcome, older.message);
        uLab_Order__c o = order(RETURN_UASSIST_NUCLEUS_ID);
        Assert.isTrue(o.uassistReturned__c, 'Older event must not overwrite');
        Assert.areEqual(Datetime.newInstanceGmt(2026, 11, 27, 16, 31, 58), o.uassistReturnedAt__c);
        Nucleus_Event__c log = [
            SELECT Status__c, Returned_Order__c FROM Nucleus_Event__c WHERE Id = :older.eventLogId WITH SYSTEM_MODE
        ];
        Assert.areEqual('Stale Ignored', log.Status__c);
        Assert.areEqual(o.Id, log.Returned_Order__c);

        // A stale event is terminal: its redelivery is a duplicate.
        Response redelivery = post(envelope(RETURNED,
            returnedPayload(RETURN_UASSIST_NUCLEUS_ID, false, '2026-11-26T20:32:43Z')));
        Assert.areEqual('duplicate', redelivery.outcome, redelivery.message);
    }

    @isTest
    static void timestampWithOffset_isComparedInUtc() {
        // 2026-11-27T18:00:00+02:00 = 16:00 UTC, older than 16:31:58 UTC.
        post(envelope(RETURNED, returnedPayload(RETURN_UASSIST_NUCLEUS_ID, true, '2026-11-27T16:31:58.000Z')));
        Response older = post(envelope(RETURNED,
            returnedPayload(RETURN_UASSIST_NUCLEUS_ID, false, '2026-11-27T18:00:00+02:00')));

        Assert.areEqual('stale_ignored', older.outcome, older.message);
        Assert.isTrue(order(RETURN_UASSIST_NUCLEUS_ID).uassistReturned__c);
    }

    // ------------------------------------------------- S7: order not found / ambiguous

    @isTest
    static void orderNotFound_returns409SoEventBridgeRetries_thenRedeliveryAfterSyncIsProcessed() {
        Map<String, Object> detail = envelope(RETURNED, returnedPayload('9999999', true, '2026-11-26T20:32:43+00:00'));

        Response missing = post(detail);

        // EventBridge API destinations retry 409 (not 404): the order may not be synced yet.
        Assert.areEqual(409, missing.statusCode, missing.message);
        Assert.areEqual('order_not_found', missing.outcome);
        List<Nucleus_Event__c> rows = logs();
        Assert.areEqual(1, rows.size());
        Assert.areEqual('Order Not Found', rows[0].Status__c);
        Assert.areEqual(missing.eventLogId, (String) rows[0].Id);

        uLab_Order__c synced = ULabOrderTestDataFactory.createOrders(
            1, [SELECT Id FROM uLab_Case__c LIMIT 1].Id, 'In Progress', null, false)[0];
        synced.orderId__c = '9999999';
        insert synced;
        Response retry = post(detail);

        Assert.areEqual(200, retry.statusCode, retry.message);
        Assert.areEqual('processed', retry.outcome, retry.message);
        Assert.areEqual(missing.eventLogId, retry.eventLogId, 'The log row is reused');
        rows = logs();
        Assert.areEqual(1, rows.size());
        Assert.areEqual('Processed', rows[0].Status__c);
        Assert.areEqual(synced.Id, rows[0].Returned_Order__c);
        Assert.isTrue(order('9999999').uassistReturned__c);
        Assert.areEqual(0, NucleusEventService.sentEmails.size());
    }

    // ------------------------------------------------- S6: equal timestamps, S10: CRB return logs

    @isTest
    static void equalTimestamp_isApplied() {
        String ts = '2026-11-27T16:31:58+00:00';
        post(envelope(RETURNED, returnedPayload(RETURN_UASSIST_NUCLEUS_ID, true, ts)));

        Response r = post(envelope(RETURNED, returnedPayload(RETURN_UASSIST_NUCLEUS_ID, false, ts)));

        Assert.areEqual(200, r.statusCode, r.message);
        Assert.areEqual('processed', r.outcome, r.message);
        Assert.isFalse(order(RETURN_UASSIST_NUCLEUS_ID).uassistReturned__c);
        Assert.areEqual(2, logs().size());
    }

    @isTest
    static void returnToCrb_logsBothOrdersProcessed_andSendsNoEmail() {
        String ts = '2026-11-27T16:31:58+00:00';

        Response a = post(envelope(RETURNED, returnedPayload(RETURN_UASSIST_NUCLEUS_ID, false, ts)));
        Response b = post(envelope(RETURNED, returnedPayload(RETURN_ALIGNER_NUCLEUS_ID, false, ts)));

        Assert.areEqual(200, a.statusCode, a.message);
        Assert.areEqual(200, b.statusCode, b.message);
        List<Nucleus_Event__c> rows = logs();
        Assert.areEqual(2, rows.size());
        for (Nucleus_Event__c l : rows) {
            Assert.areEqual('Processed', l.Status__c);
        }
        Assert.areEqual(orderId(RETURN_UASSIST_NUCLEUS_ID), rows[0].Returned_Order__c);
        Assert.areEqual(orderId(RETURN_ALIGNER_NUCLEUS_ID), rows[1].Returned_Order__c);
        Assert.areEqual(0, Limits.getEmailInvocations());
        Assert.areEqual(0, NucleusEventService.sentEmails.size());
    }

    @isTest
    static void ambiguousOrder_returns422AndLogsFailed() {
        uLab_Order__c twin = ULabOrderTestDataFactory.createOrders(
            1, [SELECT Id FROM uLab_Case__c LIMIT 1].Id, 'In Progress', null, false)[0];
        twin.orderId__c = RETURN_UASSIST_NUCLEUS_ID;
        insert twin;

        Response r = post(envelope(RETURNED, returnedPayload(RETURN_UASSIST_NUCLEUS_ID, true, '2026-11-26T20:32:43+00:00')));

        Assert.areEqual(422, r.statusCode, r.message);
        Assert.areEqual('ambiguous_order', r.outcome);
        Assert.areEqual('Failed', logs()[0].Status__c);
        Assert.areEqual(0, [SELECT COUNT() FROM uLab_Order__c WHERE uassistReturned__c = true WITH SYSTEM_MODE]);
    }

    // ------------------------------------------------- S8: order links

    @isTest
    static void nullSfdcIds_fallBackToOrderIdLookup() {
        Map<String, Object> payload = messagePayload('31020', 'Message from Communication System', UASSIST_GROUP);
        payload.put('sfdcuAssistOrderId', null);
        payload.put('sfdcAlignerOrderId', null);
        // A JSON number with a fraction part still matches the integer orderId__c.
        payload.put('alignerOrderId', Decimal.valueOf('1346217.0'));
        Id uassistId = orderId(UASSIST_NUCLEUS_ID);
        Id alignerId = orderId(ALIGNER_NUCLEUS_ID);

        Response r = post(envelope(MESSAGE_CREATED, payload));

        Assert.areEqual(200, r.statusCode, r.message);
        Nucleus_Event__c log = logs()[0];
        Assert.areEqual(uassistId, log.uAssist_Order__c);
        Assert.areEqual(alignerId, log.Aligner_Order__c);
        String html = onlyEmail().getHtmlBody();
        Assert.isTrue(html.contains('href="' + recordLink(uassistId) + '"'), html);
        Assert.isTrue(html.contains('href="' + recordLink(alignerId) + '"'), html);
    }

    @isTest
    static void ambiguousOrderIdInMessage_isNotLinked_butEmailIsSent() {
        uLab_Order__c twin = ULabOrderTestDataFactory.createOrders(
            1, [SELECT Id FROM uLab_Case__c LIMIT 1].Id, 'In Progress', null, false)[0];
        twin.orderId__c = UASSIST_NUCLEUS_ID;
        insert twin;
        Map<String, Object> payload = messagePayload('31024', 'Message from Communication System', UASSIST_GROUP);
        payload.put('sfdcuAssistOrderId', null);

        Response r = post(envelope(MESSAGE_CREATED, payload));

        Assert.areEqual(200, r.statusCode, r.message);
        Nucleus_Event__c log = logs()[0];
        Assert.isNull(log.uAssist_Order__c);
        Assert.isNull(log.uAssist_Order_Url__c);
        Assert.isTrue(log.Status_Detail__c.contains('more than one uLab_Order__c'), log.Status_Detail__c);
        Assert.areEqual(1, NucleusEventService.sentEmails.size());
    }

    @isTest
    static void unknownButWellFormedSfdcId_isStillLinked() {
        Id uassistId = orderId(UASSIST_NUCLEUS_ID);
        // Same key prefix as a real uLab_Order__c id, but no such record and no orderId__c match.
        String ghostId = String.valueOf(uassistId).left(5) + '0000000ZZZ';
        Map<String, Object> payload = messagePayload('31021', 'Message from Communication System', UASSIST_GROUP);
        payload.put('uassistOrderId', 5550001);
        payload.put('sfdcuAssistOrderId', ghostId);
        payload.put('alignerOrderId', null);
        payload.put('sfdcAlignerOrderId', 'not-an-id');

        Response r = post(envelope(MESSAGE_CREATED, payload));

        Assert.areEqual(200, r.statusCode, r.message);
        Nucleus_Event__c log = logs()[0];
        Assert.isNull(log.uAssist_Order__c);
        Assert.isNull(log.Aligner_Order__c);
        Assert.isTrue(log.uAssist_Order_Url__c.endsWith('/lightning/r/uLab_Order__c/' + Id.valueOf(ghostId) + '/view'),
            log.uAssist_Order_Url__c);
        Assert.isNull(log.Aligner_Order_Url__c);
        Assert.isNotNull(log.Status_Detail__c, 'Unresolved orders are noted');
    }

    @isTest
    static void nonHttpsClinicalViewUrl_isNotLinked() {
        Map<String, Object> payload = messagePayload('31022', 'Message from Communication System', UASSIST_GROUP);
        payload.put('clinicalViewUrl', 'javascript:alert(1)');

        Response r = post(envelope(MESSAGE_CREATED, payload));

        Assert.areEqual(200, r.statusCode, r.message);
        Nucleus_Event__c log = logs()[0];
        Assert.isNull(log.Clinical_View_Url__c);
        Assert.isTrue(log.Status_Detail__c.contains('clinicalViewUrl'), log.Status_Detail__c);
        Assert.isFalse(onlyEmail().getHtmlBody().contains('javascript:'), onlyEmail().getHtmlBody());
    }

    @isTest
    static void htmlInMessageBody_isNotRenderedAsMarkup_andNewlinesAreKept() {
        Map<String, Object> payload = messagePayload('31023', 'Message from Communication System', UASSIST_GROUP);
        payload.put('messageBody', 'first line\nsecond <b>bold</b> <script>alert(1)</script> & co');
        payload.put('senderName', 'Eve <img src=x onerror=alert(1)>');
        payload.put('messageSubject', '<i>subject</i>');

        Response r = post(envelope(MESSAGE_CREATED, payload));

        Assert.areEqual(200, r.statusCode, r.message);
        String html = onlyEmail().getHtmlBody();
        Assert.isFalse(html.contains('<script>'), 'Raw script tag: ' + html);
        Assert.isFalse(html.contains('<b>bold</b>'), 'Raw bold tag: ' + html);
        Assert.isFalse(html.contains('<img src=x'), 'Raw img tag: ' + html);
        Assert.isFalse(html.contains('<i>subject</i>'), 'Raw italic tag: ' + html);
        Assert.isTrue(html.contains('&lt;b&gt;bold&lt;/b&gt;'), 'Escaped markup shown as text: ' + html);
        Assert.isTrue(html.contains('first line<br'), 'Newline kept as a line break: ' + html);
    }

    // ------------------------------------------------- error handling

    @isTest
    static void emailSendFailure_returns500_rollsBackAndLogsFailed() {
        NucleusEventService.simulateSendFailure = true;
        Response r = post(envelope(MESSAGE_CREATED,
            messagePayload('31030', 'Message from Communication System', UASSIST_GROUP)));
        NucleusEventService.simulateSendFailure = false;

        Assert.areEqual(500, r.statusCode, r.message);
        Assert.areEqual('error', r.outcome);
        List<Nucleus_Event__c> rows = logs();
        Assert.areEqual(1, rows.size());
        Assert.areEqual('Failed', rows[0].Status__c);
        Assert.isNotNull(rows[0].Status_Detail__c);
        Assert.areEqual(0, NucleusEventService.sentEmails.size(), 'Nothing sent on failure');

        // A Failed row is processed again on redelivery.
        Map<String, Object> fixedPayload = messagePayload('31030', 'Message from Communication System', UASSIST_GROUP);
        Response retry = post(envelope(MESSAGE_CREATED, fixedPayload));
        Assert.areEqual('processed', retry.outcome, retry.message);
        Assert.areEqual((String) rows[0].Id, retry.eventLogId);
        Assert.areEqual('Processed', logs()[0].Status__c);
    }

    // ------------------------------------------------- 400 invalid payloads

    @isTest
    static void malformedReceiverEmail_is400AndSendsNothing() {
        assertInvalid(envelope(MESSAGE_CREATED,
            messagePayload('31050', 'Message from Communication System', 'uassist@mailinator.com, not an email')),
            'malformed recipient');
    }

    @isTest
    static void hugeEnvelopeTimestamp_is400() {
        Map<String, Object> detail = envelope(RETURNED, returnedPayload(RETURN_UASSIST_NUCLEUS_ID, true, '2026-11-26T20:32:43Z'));
        assertInvalid(JSON.serialize(detail).replace('"timestamp":1764150000', '"timestamp":99999999999999999999999'),
            'timestamp overflow');
    }

    @isTest
    static void invalidEnvelopes_return400AndWriteNoLog() {
        assertInvalid(null, 'empty body');
        assertInvalid('{not json', 'malformed JSON');
        assertInvalid('[1,2]', 'JSON array');
        assertInvalid(new Map<String, Object>{ 'eventType' => RETURNED }, 'missing payload');
        Map<String, Object> noType = envelope(RETURNED, returnedPayload(RETURN_UASSIST_NUCLEUS_ID, true, '2026-11-26T20:32:43Z'));
        noType.remove('eventType');
        assertInvalid(noType, 'missing eventType');
        assertInvalid(envelope('nucleus.uassistOrder.statusChanged',
            returnedPayload(RETURN_UASSIST_NUCLEUS_ID, true, '2026-11-26T20:32:43Z')), 'unsupported eventType');
        assertInvalid(envelope('NUCLEUS.UASSISTORDER.RETURNED',
            returnedPayload(RETURN_UASSIST_NUCLEUS_ID, true, '2026-11-26T20:32:43Z')), 'eventType is case-sensitive');
        Map<String, Object> noId = returnedPayload(RETURN_UASSIST_NUCLEUS_ID, true, '2026-11-26T20:32:43Z');
        noId.remove('messageEventId');
        assertInvalid(envelope(RETURNED, noId), 'missing messageEventId');
        Map<String, Object> longId = returnedPayload(RETURN_UASSIST_NUCLEUS_ID, true, '2026-11-26T20:32:43Z');
        longId.put('messageEventId', 'x'.repeat(250));
        assertInvalid(envelope(RETURNED, longId), 'messageEventId longer than the event key');
    }

    @isTest
    static void invalidReturnedPayloads_return400AndWriteNoLog() {
        Map<String, Object> p;
        p = returnedPayload(RETURN_UASSIST_NUCLEUS_ID, true, '2026-11-26T20:32:43Z');
        p.put('fieldName', 'Name');
        assertInvalid(envelope(RETURNED, p), 'fieldName not orderId__c');
        p = returnedPayload(RETURN_UASSIST_NUCLEUS_ID, true, '2026-11-26T20:32:43Z');
        p.remove('fieldValue');
        assertInvalid(envelope(RETURNED, p), 'missing fieldValue');
        p = returnedPayload(RETURN_UASSIST_NUCLEUS_ID, true, '2026-11-26T20:32:43Z');
        p.put('uassistReturned__c', 'true');
        assertInvalid(envelope(RETURNED, p), 'non-boolean uassistReturned__c');
        p = returnedPayload(RETURN_UASSIST_NUCLEUS_ID, true, '2026-11-26T20:32:43Z');
        p.put('eventTimestamp', 'yesterday');
        assertInvalid(envelope(RETURNED, p), 'unparseable eventTimestamp');
        p = returnedPayload(RETURN_UASSIST_NUCLEUS_ID, true, '2026-11-26T20:32:43Z');
        p.remove('eventTimestamp');
        assertInvalid(envelope(RETURNED, p), 'missing eventTimestamp');
        p = returnedPayload(RETURN_UASSIST_NUCLEUS_ID, true, '2026-11-26T20:32:43Z');
        p.put('eventTimestamp', '2026-13-40T20:32:43Z');
        assertInvalid(envelope(RETURNED, p), 'out of range eventTimestamp');
        Assert.isFalse(order(RETURN_UASSIST_NUCLEUS_ID).uassistReturned__c, 'Order untouched');
    }

    @isTest
    static void invalidMessagePayloads_return400AndSendNothing() {
        Map<String, Object> p = messagePayload('31040', 'Message from Communication System', UASSIST_GROUP);
        p.remove('emailHeader');
        assertInvalid(envelope(MESSAGE_CREATED, p), 'missing emailHeader');
        p = messagePayload('31041', 'Message from Communication System', '  ');
        assertInvalid(envelope(MESSAGE_CREATED, p), 'blank receiverEmail');
        Assert.areEqual(0, Limits.getEmailInvocations());
    }

    // ------------------------------------------------- review findings (R3-001 .. R3-003)

    @isTest
    static void concurrentDeliveryCommittedFirst_isDuplicate_andSendsNoSecondEmail() {
        // Another delivery of the same event commits its Processed row after this one read "no row yet".
        NucleusEventService.simulateConcurrentCommitStatus = 'Processed';
        Response r = post(envelope(MESSAGE_CREATED,
            messagePayload('31060', 'Message from Communication System', UASSIST_GROUP)));
        NucleusEventService.simulateConcurrentCommitStatus = null;

        Assert.areEqual(200, r.statusCode, r.message);
        Assert.areEqual('duplicate', r.outcome, r.message);
        Assert.areEqual(0, NucleusEventService.sentEmails.size(), 'No second email');
        Assert.areEqual(0, Limits.getEmailInvocations(), 'No sendEmail call');
        List<Nucleus_Event__c> rows = logs();
        Assert.areEqual(1, rows.size());
        Assert.areEqual((String) rows[0].Id, r.eventLogId);
        Assert.areEqual('Processed', rows[0].Status__c, 'The concurrent row is not overwritten');
    }

    @isTest
    static void concurrentDeliveryNotTerminal_returns409SoEventBridgeRetries() {
        NucleusEventService.simulateConcurrentCommitStatus = 'Order Not Found';
        Response r = post(envelope(RETURNED,
            returnedPayload(RETURN_UASSIST_NUCLEUS_ID, true, '2026-11-26T20:32:43+00:00')));
        NucleusEventService.simulateConcurrentCommitStatus = null;

        Assert.areEqual(409, r.statusCode, r.message);
        Assert.areEqual('concurrent_delivery', r.outcome, r.message);
        Assert.isFalse(order(RETURN_UASSIST_NUCLEUS_ID).uassistReturned__c, 'Order untouched');
        List<Nucleus_Event__c> rows = logs();
        Assert.areEqual(1, rows.size());
        Assert.areEqual('Order Not Found', rows[0].Status__c, 'The concurrent row is not overwritten');
    }

    @isTest
    static void duplicateValueFromOtherDml_returns500AndLogsFailed_notDuplicate() {
        // A DUPLICATE_VALUE raised while processing (for example by order automation) is not a redelivery.
        NucleusEventService.simulateUnrelatedDuplicateValue = true;
        Response r = post(envelope(RETURNED,
            returnedPayload(RETURN_UASSIST_NUCLEUS_ID, true, '2026-11-26T20:32:43+00:00')));
        NucleusEventService.simulateUnrelatedDuplicateValue = false;

        Assert.areEqual(500, r.statusCode, r.message);
        Assert.areEqual('error', r.outcome, r.message);
        Assert.isFalse(order(RETURN_UASSIST_NUCLEUS_ID).uassistReturned__c, 'Order untouched');
        List<Nucleus_Event__c> rows = logs();
        Assert.areEqual(1, rows.size(), 'Only the Failed row; the simulated rows were rolled back');
        Assert.areEqual('Failed', rows[0].Status__c);
        Assert.areEqual((String) rows[0].Id, r.eventLogId);
        Assert.isTrue(rows[0].Status_Detail__c.contains('DUPLICATE_VALUE'), rows[0].Status_Detail__c);
    }

    @isTest
    static void millisecondEnvelopeTimestamp_isAccepted() {
        Map<String, Object> detail = envelope(MESSAGE_CREATED,
            messagePayload('31070', 'Message from Communication System', UASSIST_GROUP));
        detail.put('timestamp', 1764150000123L);
        Response r = post(detail);

        Assert.areEqual(200, r.statusCode, r.message);
        Assert.areEqual('processed', r.outcome, r.message);
        Assert.areEqual(1, NucleusEventService.sentEmails.size());
        Assert.areEqual(1, Limits.getEmailInvocations());
        Assert.areEqual(Datetime.newInstance(1764150000123L), logs()[0].Event_Timestamp__c);
    }

    @isTest
    static void envelopeTimestampAtMillisThreshold_isMilliseconds() {
        Map<String, Object> detail = envelope(MESSAGE_CREATED,
            messagePayload('31073', 'Message from Communication System', UASSIST_GROUP));
        detail.put('timestamp', 100000000000L);
        Response r = post(detail);

        Assert.areEqual(200, r.statusCode, r.message);
        Assert.areEqual('processed', r.outcome, r.message);
        Assert.areEqual(Datetime.newInstance(100000000000L), logs()[0].Event_Timestamp__c);
    }

    @isTest
    static void zeroEnvelopeTimestamp_isAccepted() {
        Map<String, Object> detail = envelope(MESSAGE_CREATED,
            messagePayload('31074', 'Message from Communication System', UASSIST_GROUP));
        detail.put('timestamp', 0);
        Response r = post(detail);

        Assert.areEqual(200, r.statusCode, r.message);
        Assert.areEqual('processed', r.outcome, r.message);
        Assert.areEqual(Datetime.newInstance(0L), logs()[0].Event_Timestamp__c);
    }

    @isTest
    static void secondsEnvelopeTimestamp_isStillReadAsSeconds() {
        Response r = post(envelope(MESSAGE_CREATED,
            messagePayload('31071', 'Message from Communication System', UASSIST_GROUP)));

        Assert.areEqual(200, r.statusCode, r.message);
        Assert.areEqual('processed', r.outcome, r.message);
        Assert.areEqual(Datetime.newInstance(1764150000L * 1000L), logs()[0].Event_Timestamp__c);
    }

    @isTest
    static void outOfRangeEnvelopeTimestamp_is400() {
        Map<String, Object> detail = envelope(MESSAGE_CREATED,
            messagePayload('31072', 'Message from Communication System', UASSIST_GROUP));
        detail.put('timestamp', 999999999999999L);
        assertInvalid(detail, 'timestamp beyond the supported date range');
        detail.put('timestamp', -1);
        assertInvalid(detail, 'negative timestamp');
        // Largest value still read as seconds: multiplied to milliseconds it is past year 4000.
        detail.put('timestamp', 99999999999L);
        assertInvalid(detail, 'largest seconds value below the milliseconds threshold');
    }
}
