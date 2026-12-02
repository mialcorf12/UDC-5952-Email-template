/**
 * UDC-5953 / UDC-6009: inbound endpoint for Nucleus events routed from AWS EventBridge
 * (event-stream-bus, source nucleus-platform).
 *
 * POST /services/apexrest/nucleus/events
 * Body: the EventBridge Detail ({id, timestamp, eventType, source, message, userContext, payload, priority})
 * or the full EventBridge event (its "detail" object is unwrapped).
 * Response: {"outcome": ..., "message": ..., "eventLogId": ...} with the HTTP status of the outcome
 * (200 processed / duplicate / stale_ignored, 400 invalid, 409 order_not_found / concurrent_delivery,
 * 422 ambiguous_order, 500 error). EventBridge retries 409 and 5xx. See README.md for the full contract.
 */
@RestResource(urlMapping='/nucleus/events/*')
global with sharing class NucleusEventResource {

    @HttpPost
    global static void receive() {
        RestRequest req = RestContext.request;
        RestResponse res = RestContext.response;
        String body = (req == null || req.requestBody == null) ? null : req.requestBody.toString();

        NucleusEventService.Result result = NucleusEventService.handle(body);

        res.statusCode = result.statusCode;
        res.addHeader('Content-Type', 'application/json');
        res.responseBody = Blob.valueOf(JSON.serialize(new Map<String, Object>{
            'outcome' => result.outcome,
            'message' => result.message,
            'eventLogId' => result.eventLogId
        }));
    }
}
