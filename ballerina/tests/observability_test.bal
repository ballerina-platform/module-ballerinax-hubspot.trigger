// Copyright (c) 2026, WSO2 LLC. (http://www.wso2.com).
//
// WSO2 LLC. licenses this file to you under the Apache License,
// Version 2.0 (the "License"); you may not use this file except
// in compliance with the License.
// You may obtain a copy of the License at
//
// http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing,
// software distributed under the License is distributed on an
// "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY
// KIND, either express or implied.  See the License for the
// specific language governing permissions and limitations
// under the License.

import ballerina/crypto;
import ballerina/http;
import ballerina/io;
import ballerina/lang.runtime;
import ballerina/observe;
import ballerina/test;
import ballerina/time;

const OBS_TEST_PORT = 9192;
const OBS_TEST_BASE_PATH = "obs";

// Only `ContactService` is attached here, so deal events reach a dispatcher that has no service for them
listener Listener obsTestListener = check new ({
    webhookSecret: TRIGGER_TEST_SECRET,
    callbackUrl: TRIGGER_TEST_CALLBACK_URL
}, OBS_TEST_PORT);

final http:Client obsClient = check new (string `http://localhost:${OBS_TEST_PORT}`);

service ContactService /obs on obsTestListener {
    isolated remote function onContactCreation(WebhookEvent payload) returns error? {}
    isolated remote function onContactDeletion(WebhookEvent payload) returns error? {}
    isolated remote function onContactPropertyChange(WebhookEvent payload) returns error? {}
    isolated remote function onContactAssociationChange(WebhookEvent payload) returns error? {}
    isolated remote function onContactMerge(WebhookEvent payload) returns error? {}
    isolated remote function onContactRestore(WebhookEvent payload) returns error? {}
    isolated remote function onContactPrivacyDeletion(WebhookEvent payload) returns error? {}
}

final readonly & ListenerEndpoint TEST_ENDPOINT = {serverAddress: "0.0.0.0", serverPort: TRIGGER_TEST_PORT.toString()};
final readonly & EventContext MAIN_EVENT = eventContext(TEST_ENDPOINT, "");
final readonly & EventContext OBS_EVENT = eventContext({serverAddress: "0.0.0.0",
    serverPort: OBS_TEST_PORT.toString()}, OBS_TEST_BASE_PATH);

function fixtureEvent(string subscriptionType) returns map<json>|error {
    json fixture = check io:fileReadJson(string `${TRIGGER_PAYLOAD_DIR}/${subscriptionType}.json`);
    json[] events = check fixture.ensureType();
    map<json> event = check events[0].ensureType();
    return event.clone();
}

function signedHeaders(string body, string? timestamp = ()) returns map<string>|error {
    string requestTimestamp = timestamp ?: (time:utcNow()[0] * 1000).toString();
    byte[] digest = check crypto:hmacSha256(
            string `POST${TRIGGER_TEST_CALLBACK_URL}${body}${requestTimestamp}`.toBytes(), TRIGGER_TEST_SECRET.toBytes());
    return {"X-HubSpot-Request-Timestamp": requestTimestamp, "X-HubSpot-Signature-v3": digest.toBase64()};
}

# Posts a webhook body, signed unless headers are given.
#
# + httpClient - The client of the listener
# + path - The path the dispatcher is attached at
# + body - The body
# + headers - The headers to send instead of a correct signature
# + return - The response and the size of the body sent
function postWebhook(http:Client httpClient, string path, json body, map<string>? headers = ())
        returns [http:Response, int]|error {
    string bodyText = body.toJsonString();
    map<string> requestHeaders = headers ?: check signedHeaders(bodyText);
    http:Response response = check httpClient->post(path, bodyText, requestHeaders, "application/json");
    return [response, bodyText.toBytes().length()];
}

function counterValue(string name, map<string> tags) returns int {
    observe:Counter|observe:Gauge? metric = observe:lookupMetric(name, tags);
    return metric is observe:Counter ? metric.getValue() : 0;
}

function eventCount(EventContext context, string stage, string outcome, string reason, string handlerName,
        string eventType) returns int =>
    counterValue(METRIC_EVENTS, eventTotalTags(context, stage, outcome, reason, handlerName, eventType));

function bytesCount(EventContext context) returns int =>
    counterValue(METRIC_EVENT_BYTES_TRANSFERRED, bytesTransferredTags(context));

// Events are dispatched after the answer, so the `received` count can lag the response
function waitForEventCount(EventContext context, string stage, string outcome, string reason, string handlerName,
        string eventType, int expected) returns int {
    int count = eventCount(context, stage, outcome, reason, handlerName, eventType);
    foreach int i in 0 ..< 40 {
        if count >= expected {
            break;
        }
        runtime:sleep(0.05);
        count = eventCount(context, stage, outcome, reason, handlerName, eventType);
    }
    runtime:sleep(0.1);
    return count;
}

@test:Config {groups: ["observability"]}
function testMetricsAreEnabledForTests() {
    test:assertTrue(observe:isMetricsEnabled(), "tests/Config.toml should enable metrics");
}

@test:Config {groups: ["observability"]}
function testSettledOutcome() {
    test:assertEquals(settledOutcome(200), "accepted");
    test:assertEquals(settledOutcome(204), "accepted");
    test:assertEquals(settledOutcome(401), "rejected");
    test:assertEquals(settledOutcome(404), "rejected");
    test:assertEquals(settledOutcome(500), "released");
    test:assertEquals(settledOutcome(503), "released");
}

@test:Config {groups: ["observability"]}
function testEventTypeOfEverySubscriptionType() {
    map<string> expected = {
        "company.creation": "create",
        "contact.restore": "create",
        "deal.propertyChange": "update",
        "ticket.associationChange": "update",
        "line_item.merge": "update",
        "product.deletion": "delete",
        "contact.privacyDeletion": "delete",
        "conversation.newMessage": "message",
        "contact.someFutureChange": "notification",
        "": "notification"
    };
    foreach [string, string] [subscriptionType, eventType] in expected.entries() {
        test:assertEquals(subscriptionEventType(subscriptionType), eventType, subscriptionType);
    }
    test:assertEquals(eventTypeOf({subscriptionType: "deal.creation"}), "create");
    test:assertEquals(eventTypeOf({eventId: 1}), "none");
    test:assertEquals(eventTypeOf({subscriptionType: 5}), "none");
    test:assertEquals(eventTypeOf("not an event"), "none");
}

@test:Config {groups: ["observability"]}
function testEveryFixtureHasAKnownEventType() returns error? {
    foreach string subscriptionType in ["company", "contact", "deal", "ticket", "product", "line_item"]
            .map(objectType => objectType + ".creation") {
        test:assertEquals(eventTypeOf(check fixtureEvent(subscriptionType)), "create", subscriptionType);
    }
    test:assertEquals(eventTypeOf(check fixtureEvent("conversation.propertyChange")), "update");
    test:assertEquals(eventTypeOf(check fixtureEvent("conversation.privacyDeletion")), "delete");
}

@test:Config {groups: ["observability"]}
function testEventContextAndEndpoint() returns error? {
    test:assertEquals(MAIN_EVENT.template, "/");
    test:assertEquals(OBS_EVENT.template, "/obs");
    test:assertEquals(eventContext(TEST_ENDPOINT, "a/b").template, "/a/b");
    http:Listener httpListener = check new (9193);
    test:assertEquals(resolveListenerEndpoint(httpListener), {serverAddress: "0.0.0.0", serverPort: "9193"});
    http:Listener localListener = check new (9194, host = "LocalHost");
    test:assertEquals(resolveListenerEndpoint(localListener), {serverAddress: "localhost", serverPort: "9194"});
}

@test:Config {groups: ["observability"]}
function testEventTotalTags() {
    map<string> tags = eventTotalTags(MAIN_EVENT, STAGE_RECEIVED, OUTCOME_SUCCESS, NONE, "onDealCreation", "create");
    test:assertEquals(tags, {
        "module": "hubspot.trigger",
        "protocol": "http_webhook",
        "type": "listener",
        "server.address": "0.0.0.0",
        "server.port": "9091",
        "destination.template": "/",
        "destination.kind": "endpoint",
        "consumer.group": "none",
        "destination.partition": "none",
        "event.stage": "received",
        "event.outcome": "success",
        "event.outcome_reason": "none",
        "handler.name": "onDealCreation",
        "event.type": "create",
        "event.backfill": "none"
    });
    test:assertEquals(eventTotalTags(OBS_EVENT, STAGE_SETTLED, OUTCOME_REJECTED, NONE, NONE, NONE).keys().sort(),
            tags.keys().sort());
}

@test:Config {groups: ["observability"]}
function testBytesTransferredDatabindingAndRuntimeTags() {
    test:assertEquals(bytesTransferredTags(OBS_EVENT), {
        "module": "hubspot.trigger",
        "protocol": "http_webhook",
        "type": "listener",
        "server.address": "0.0.0.0",
        "server.port": "9192",
        "destination.template": "/obs",
        "destination.kind": "endpoint",
        "direction": "inbound"
    });
    map<string> databinding = databindingTags(MAIN_EVENT, "onDealMerge", NONE);
    test:assertEquals(databinding["handler.name"], "onDealMerge");
    test:assertEquals(databinding["error.type"], "none");
    test:assertEquals(runtimeContextTags(OBS_EVENT), {
        "module": "hubspot.trigger",
        "protocol": "http_webhook",
        "type": "listener",
        "destination.template": "/obs"
    });
}

type TestBindingError distinct error;

@test:Config {groups: ["observability"]}
function testRejectionReasonAndErrorType() {
    test:assertEquals(rejectionReason(error("Unauthorized: Signature Mismatch")), "signature_invalid");
    test:assertEquals(rejectionReason(error("Unauthorized: Request Timestamp Expired")), "signature_invalid");
    test:assertEquals(rejectionReason(error("Failed to read the payload")), "validation_failed");
    test:assertEquals(errorTypeName(error("plain")), "error");
    test:assertEquals(errorTypeName(error TestBindingError("named")), "TestBindingError");
}

@test:Config {groups: ["observability"]}
function testBatchCountsEachEvent() returns error? {
    int createdContacts = eventCount(MAIN_EVENT, STAGE_RECEIVED, OUTCOME_SUCCESS, NONE, "onContactCreation", "create");
    int changedContacts = eventCount(MAIN_EVENT, STAGE_RECEIVED, OUTCOME_SUCCESS, NONE, "onContactPropertyChange",
            "update");
    int mergedDeals = eventCount(MAIN_EVENT, STAGE_RECEIVED, OUTCOME_SUCCESS, NONE, "onDealMerge", "update");
    int settledCreates = eventCount(MAIN_EVENT, STAGE_SETTLED, OUTCOME_ACCEPTED, NONE, NONE, "create");
    int settledUpdates = eventCount(MAIN_EVENT, STAGE_SETTLED, OUTCOME_ACCEPTED, NONE, NONE, "update");
    int bytes = bytesCount(MAIN_EVENT);

    json[] batch = [
        check fixtureEvent("contact.creation"),
        check fixtureEvent("contact.propertyChange"),
        check fixtureEvent("deal.merge"),
        check fixtureEvent("contact.propertyChange")
    ];
    [http:Response, int] [response, size] = check postWebhook(triggerClient, "/", batch);
    test:assertEquals(response.statusCode, http:STATUS_OK);

    test:assertEquals(waitForEventCount(MAIN_EVENT, STAGE_RECEIVED, OUTCOME_SUCCESS, NONE, "onDealMerge", "update",
            mergedDeals + 1), mergedDeals + 1);
    test:assertEquals(eventCount(MAIN_EVENT, STAGE_RECEIVED, OUTCOME_SUCCESS, NONE, "onContactCreation", "create"),
            createdContacts + 1);
    test:assertEquals(eventCount(MAIN_EVENT, STAGE_RECEIVED, OUTCOME_SUCCESS, NONE, "onContactPropertyChange",
            "update"), changedContacts + 2);
    test:assertEquals(eventCount(MAIN_EVENT, STAGE_SETTLED, OUTCOME_ACCEPTED, NONE, NONE, "create"),
            settledCreates + 1);
    test:assertEquals(eventCount(MAIN_EVENT, STAGE_SETTLED, OUTCOME_ACCEPTED, NONE, NONE, "update"),
            settledUpdates + 3);
    test:assertEquals(bytesCount(MAIN_EVENT), bytes + size);
}

@test:Config {groups: ["observability"]}
function testBadSignatureCountsTheRequestOnce() returns error? {
    int received = eventCount(MAIN_EVENT, STAGE_RECEIVED, OUTCOME_SKIPPED, REASON_SIGNATURE_INVALID, NONE, NONE);
    int settled = eventCount(MAIN_EVENT, STAGE_SETTLED, OUTCOME_REJECTED, NONE, NONE, NONE);
    int success = eventCount(MAIN_EVENT, STAGE_RECEIVED, OUTCOME_SUCCESS, NONE, "onTicketCreation", "create");
    int bytes = bytesCount(MAIN_EVENT);

    json[] batch = [check fixtureEvent("ticket.creation"), check fixtureEvent("ticket.creation")];
    map<string> headers = check signedHeaders(batch.toJsonString());
    headers["X-HubSpot-Signature-v3"] = "d3Jvbmctc2lnbmF0dXJl";
    [http:Response, int] [response, size] = check postWebhook(triggerClient, "/", batch, headers);
    test:assertEquals(response.statusCode, http:STATUS_UNAUTHORIZED);

    test:assertEquals(waitForEventCount(MAIN_EVENT, STAGE_RECEIVED, OUTCOME_SKIPPED, REASON_SIGNATURE_INVALID, NONE,
            NONE, received + 1), received + 1);
    test:assertEquals(eventCount(MAIN_EVENT, STAGE_SETTLED, OUTCOME_REJECTED, NONE, NONE, NONE), settled + 1);
    test:assertEquals(eventCount(MAIN_EVENT, STAGE_RECEIVED, OUTCOME_SUCCESS, NONE, "onTicketCreation", "create"),
            success);
    test:assertEquals(bytesCount(MAIN_EVENT), bytes + size);
}

@test:Config {groups: ["observability"]}
function testExpiredTimestampIsSignatureInvalid() returns error? {
    int received = eventCount(MAIN_EVENT, STAGE_RECEIVED, OUTCOME_SKIPPED, REASON_SIGNATURE_INVALID, NONE, NONE);
    json[] batch = [check fixtureEvent("ticket.deletion")];
    string staleTimestamp = ((time:utcNow()[0] - 600) * 1000).toString();
    [http:Response, int] [response, _] = check postWebhook(triggerClient, "/", batch,
            check signedHeaders(batch.toJsonString(), staleTimestamp));
    test:assertEquals(response.statusCode, http:STATUS_UNAUTHORIZED);
    test:assertEquals(waitForEventCount(MAIN_EVENT, STAGE_RECEIVED, OUTCOME_SKIPPED, REASON_SIGNATURE_INVALID, NONE,
            NONE, received + 1), received + 1);
}

@test:Config {groups: ["observability"]}
function testBodyThatIsNotABatchIsInvalidAndReleased() returns error? {
    int received = eventCount(MAIN_EVENT, STAGE_RECEIVED, OUTCOME_SKIPPED, REASON_VALIDATION_FAILED, NONE, NONE);
    int settled = eventCount(MAIN_EVENT, STAGE_SETTLED, OUTCOME_RELEASED, NONE, NONE, NONE);
    [http:Response, int] [response, _] = check postWebhook(triggerClient, "/", check fixtureEvent("deal.creation"));
    test:assertEquals(response.statusCode, http:STATUS_INTERNAL_SERVER_ERROR);
    test:assertEquals(eventCount(MAIN_EVENT, STAGE_RECEIVED, OUTCOME_SKIPPED, REASON_VALIDATION_FAILED, NONE, NONE),
            received + 1);
    test:assertEquals(eventCount(MAIN_EVENT, STAGE_SETTLED, OUTCOME_RELEASED, NONE, NONE, NONE), settled + 1);
}

@test:Config {groups: ["observability"]}
function testUnreadableEventsAreInvalid() returns error? {
    int missingType = eventCount(MAIN_EVENT, STAGE_RECEIVED, OUTCOME_SKIPPED, REASON_VALIDATION_FAILED, NONE, NONE);
    int unbindable = eventCount(MAIN_EVENT, STAGE_RECEIVED, OUTCOME_SKIPPED, REASON_VALIDATION_FAILED,
            "onProductCreation", "create");
    int settledUnknown = eventCount(MAIN_EVENT, STAGE_SETTLED, OUTCOME_ACCEPTED, NONE, NONE, NONE);
    int restored = eventCount(MAIN_EVENT, STAGE_RECEIVED, OUTCOME_SUCCESS, NONE, "onProductRestore", "create");

    map<json> withoutType = check fixtureEvent("product.creation");
    _ = withoutType.remove("subscriptionType");
    map<json> wrongField = check fixtureEvent("product.creation");
    wrongField["eventId"] = "not a number";
    json[] batch = [withoutType, wrongField, check fixtureEvent("product.restore")];
    [http:Response, int] [response, _] = check postWebhook(triggerClient, "/", batch);
    test:assertEquals(response.statusCode, http:STATUS_OK);

    test:assertEquals(waitForEventCount(MAIN_EVENT, STAGE_RECEIVED, OUTCOME_SUCCESS, NONE, "onProductRestore",
            "create", restored + 1), restored + 1);
    test:assertEquals(eventCount(MAIN_EVENT, STAGE_RECEIVED, OUTCOME_SKIPPED, REASON_VALIDATION_FAILED, NONE, NONE),
            missingType + 1);
    test:assertEquals(eventCount(MAIN_EVENT, STAGE_RECEIVED, OUTCOME_SKIPPED, REASON_VALIDATION_FAILED,
            "onProductCreation", "create"), unbindable + 1);
    test:assertEquals(eventCount(MAIN_EVENT, STAGE_SETTLED, OUTCOME_ACCEPTED, NONE, NONE, NONE), settledUnknown + 1);
}

@test:Config {groups: ["observability"]}
function testEventsWithoutHandler() returns error? {
    int unknownType = eventCount(OBS_EVENT, STAGE_RECEIVED, OUTCOME_SKIPPED, REASON_NO_HANDLER_MATCHED, NONE,
            "notification");
    int notAttached = eventCount(OBS_EVENT, STAGE_RECEIVED, OUTCOME_SKIPPED, REASON_NO_HANDLER_MATCHED, NONE, "delete");
    int handled = eventCount(OBS_EVENT, STAGE_RECEIVED, OUTCOME_SUCCESS, NONE, "onContactDeletion", "delete");
    int settled = eventCount(OBS_EVENT, STAGE_SETTLED, OUTCOME_ACCEPTED, NONE, NONE, "delete");

    map<json> futureType = check fixtureEvent("contact.creation");
    futureType["subscriptionType"] = "contact.someFutureChange";
    json[] batch = [futureType, check fixtureEvent("deal.deletion"), check fixtureEvent("contact.deletion")];
    [http:Response, int] [response, _] = check postWebhook(obsClient, "/obs", batch);
    test:assertEquals(response.statusCode, http:STATUS_OK);

    test:assertEquals(waitForEventCount(OBS_EVENT, STAGE_RECEIVED, OUTCOME_SUCCESS, NONE, "onContactDeletion",
            "delete", handled + 1), handled + 1);
    test:assertEquals(eventCount(OBS_EVENT, STAGE_RECEIVED, OUTCOME_SKIPPED, REASON_NO_HANDLER_MATCHED, NONE,
            "notification"), unknownType + 1);
    test:assertEquals(eventCount(OBS_EVENT, STAGE_RECEIVED, OUTCOME_SKIPPED, REASON_NO_HANDLER_MATCHED, NONE,
            "delete"), notAttached + 1);
    test:assertEquals(eventCount(OBS_EVENT, STAGE_SETTLED, OUTCOME_ACCEPTED, NONE, NONE, "delete"), settled + 2);
}

@test:Config {groups: ["observability"]}
function testDatabindingDurationIsRecorded() returns error? {
    _ = check postWebhook(triggerClient, "/", [check fixtureEvent("line_item.creation")]);
    map<string> tags = databindingTags(MAIN_EVENT, "onLineItemCreation", NONE);
    observe:Metric? recorded = ();
    foreach int i in 0 ..< 40 {
        // `lookupMetric` cannot return a gauge that keeps statistics, so the registry is searched instead
        observe:Metric[] matches = observe:getAllMetrics().filter(metric =>
                metric.name == METRIC_DATABINDING_DURATION && metric.tags == tags);
        if matches.length() > 0 {
            recorded = matches[0];
            break;
        }
        runtime:sleep(0.05);
    }
    test:assertTrue(recorded is observe:Metric, "event_databinding_duration_seconds should be recorded");
}

@test:Config {groups: ["observability"]}
function testBodySentWithoutContentLengthIsMeasuredAndStillDispatched() returns error? {
    http:Client chunkingClient = check new (string `http://localhost:${TRIGGER_TEST_PORT}`,
        http1Settings = {chunking: http:CHUNKING_ALWAYS}
    );
    int bytes = bytesCount(MAIN_EVENT);
    int received = eventCount(MAIN_EVENT, STAGE_RECEIVED, OUTCOME_SUCCESS, NONE, "onLineItemDeletion", "delete");
    [http:Response, int] [response, size] = check postWebhook(chunkingClient, "/",
            [check fixtureEvent("line_item.deletion")]);
    test:assertEquals(response.statusCode, http:STATUS_OK);
    test:assertEquals(waitForEventCount(MAIN_EVENT, STAGE_RECEIVED, OUTCOME_SUCCESS, NONE, "onLineItemDeletion",
            "delete", received + 1), received + 1);
    test:assertEquals(bytesCount(MAIN_EVENT), bytes + size);
}

@test:Config {groups: ["observability"]}
function testNoTagCarriesAccountOrRecordData() returns error? {
    map<json> event = check fixtureEvent("contact.propertyChange");
    map<string>[] tagSets = [
        eventTotalTags(MAIN_EVENT, STAGE_RECEIVED, OUTCOME_SUCCESS, NONE, "onContactPropertyChange",
                eventTypeOf(event)),
        bytesTransferredTags(MAIN_EVENT),
        runtimeContextTags(MAIN_EVENT)
    ];
    foreach map<string> tags in tagSets {
        foreach string value in tags {
            foreach string sensitive in ["portalId", "appId", "objectId", "sourceId", "propertyValue"] {
                test:assertFalse(value.includes(event[sensitive].toString()), string `${sensitive}: ${value}`);
            }
            test:assertFalse(value.includes(TRIGGER_TEST_SECRET), value);
        }
    }
}

@test:Config {groups: ["observability"]}
function testRequestArrivedCountsTheBodyOnceForABatch() {
    int bytes = bytesCount(OBS_EVENT);
    observeRequestArrived(OBS_EVENT, 120, 5);
    test:assertEquals(bytesCount(OBS_EVENT), bytes + 120);
}
