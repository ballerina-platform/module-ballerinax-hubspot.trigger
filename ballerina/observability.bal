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

// Event-integration metrics and span tags for the webhook deliveries (push receiver).
// Hand-written: keep it, and the calls into it, when the trigger is regenerated (see docs/spec/sanitations.md).

import ballerina/http;
import ballerina/log;
import ballerina/observe;
import ballerina/time;

const METRIC_EVENTS = "event_total";
const METRIC_EVENTS_DESC = "Events finishing each stage of their lifecycle";
const METRIC_EVENT_BYTES_TRANSFERRED = "event_bytes_transferred_total";
const METRIC_EVENT_BYTES_TRANSFERRED_DESC = "Total payload bytes moved";
const METRIC_DATABINDING_DURATION = "event_databinding_duration_seconds";
const METRIC_DATABINDING_DURATION_DESC = "Time taken to bind received payloads to the handler's type";

const TAG_ERROR_TYPE = "error.type";
const TAG_SERVER_ADDRESS = "server.address";
const TAG_SERVER_PORT = "server.port";

const TAG_MODULE = "module";
const TAG_PROTOCOL = "protocol";
const TAG_TYPE = "type";
const TAG_DIRECTION = "direction";

const TAG_DESTINATION_TEMPLATE = "destination.template";
const TAG_DESTINATION_KIND = "destination.kind";
const TAG_CONSUMER_GROUP = "consumer.group";
const TAG_DESTINATION_PARTITION = "destination.partition";

const TAG_EVENT_STAGE = "event.stage";
const TAG_EVENT_OUTCOME = "event.outcome";
const TAG_EVENT_OUTCOME_REASON = "event.outcome_reason";
const TAG_HANDLER_NAME = "handler.name";
const TAG_EVENT_TYPE = "event.type";
const TAG_EVENT_BACKFILL = "event.backfill";
const TAG_EVENT_BATCH_SIZE = "event.batch_size";

const NONE = "none";

const MODULE_HUBSPOT_TRIGGER = "hubspot.trigger";
const PROTOCOL_HTTP_WEBHOOK = "http_webhook";
const TYPE_LISTENER = "listener";
const DESTINATION_KIND_ENDPOINT = "endpoint";
const DIRECTION_INBOUND = "inbound";

const EVENT_TYPE_CREATE = "create";
const EVENT_TYPE_UPDATE = "update";
const EVENT_TYPE_DELETE = "delete";
const EVENT_TYPE_MESSAGE = "message";
const EVENT_TYPE_NOTIFICATION = "notification";

const STAGE_RECEIVED = "received";
const STAGE_SETTLED = "settled";

const OUTCOME_SUCCESS = "success";
const OUTCOME_SKIPPED = "skipped";
const OUTCOME_ACCEPTED = "accepted";
const OUTCOME_REJECTED = "rejected";
const OUTCOME_RELEASED = "released";

const REASON_SIGNATURE_INVALID = "signature_invalid";
const REASON_VALIDATION_FAILED = "validation_failed";
const REASON_NO_HANDLER_MATCHED = "no_handler_matched";
const REASON_ACK_FAILED = "ack_failed";

const SIGNATURE_ERROR_PREFIX = "Unauthorized:";

final readonly & observe:StatisticConfig[] DURATION_STATISTICS = [
    {percentiles: [0.5, 0.75, 0.9, 0.95, 0.99], timeWindow: 300000, buckets: 10}
];

// `event.type` by the action part of a HubSpot `subscriptionType` (`<object>.<action>`); any other action is
// a `notification`
final readonly & map<string> EVENT_TYPES_BY_ACTION = {
    "creation": EVENT_TYPE_CREATE,
    "restore": EVENT_TYPE_CREATE,
    "propertyChange": EVENT_TYPE_UPDATE,
    "associationChange": EVENT_TYPE_UPDATE,
    "merge": EVENT_TYPE_UPDATE,
    "deletion": EVENT_TYPE_DELETE,
    "privacyDeletion": EVENT_TYPE_DELETE,
    "newMessage": EVENT_TYPE_MESSAGE
};

type ListenerEndpoint record {|
    string serverAddress;
    string serverPort;
|};

type EventContext record {|
    string serverAddress;
    string serverPort;
    string template;
|};

isolated function resolveListenerEndpoint(http:Listener httpListener) returns readonly & ListenerEndpoint {
    string|error host = trap httpListener.getConfig().host;
    int|error port = trap httpListener.getPort();
    return {
        serverAddress: host is string && host.trim().length() > 0 ? host.trim().toLowerAscii() : NONE,
        serverPort: port is int && port > 0 && port <= 65535 ? port.toString() : NONE
    };
}

isolated function eventContext(ListenerEndpoint endpoint, string basePath) returns readonly & EventContext => {
    serverAddress: endpoint.serverAddress,
    serverPort: endpoint.serverPort,
    template: string `/${basePath}`
};

isolated function subscriptionEventType(string subscriptionType) returns string {
    int? separator = subscriptionType.lastIndexOf(".");
    string action = separator is int ? subscriptionType.substring(separator + 1) : subscriptionType;
    return EVENT_TYPES_BY_ACTION[action] ?: EVENT_TYPE_NOTIFICATION;
}

isolated function eventTypeOf(json event) returns string {
    json|error subscriptionType = event.subscriptionType;
    return subscriptionType is string ? subscriptionEventType(subscriptionType) : NONE;
}

isolated function settledOutcome(int statusCode) returns string {
    if statusCode >= 200 && statusCode < 300 {
        return OUTCOME_ACCEPTED;
    }
    if statusCode >= 500 {
        return OUTCOME_RELEASED;
    }
    return OUTCOME_REJECTED;
}

// A failure to read the request while checking it is not a wrong signature
isolated function rejectionReason(error verifyError) returns string =>
    verifyError.message().startsWith(SIGNATURE_ERROR_PREFIX) ? REASON_SIGNATURE_INVALID : REASON_VALIDATION_FAILED;

isolated function errorTypeName(error err) returns string {
    string name = (typeof err).toString();
    if name.startsWith("typedesc ") {
        name = name.substring(9);
    }
    int? separator = name.lastIndexOf(":");
    if separator is int {
        name = name.substring(separator + 1);
    }
    return name.trim().length() > 0 ? name.trim() : "error";
}

isolated function eventTotalTags(EventContext context, string stage, string outcome, string reason,
        string handlerName, string eventType) returns map<string> {
    map<string> tags = destinationTags(context);
    tags[TAG_CONSUMER_GROUP] = NONE;
    tags[TAG_DESTINATION_PARTITION] = NONE;
    tags[TAG_EVENT_STAGE] = stage;
    tags[TAG_EVENT_OUTCOME] = outcome;
    tags[TAG_EVENT_OUTCOME_REASON] = reason;
    tags[TAG_HANDLER_NAME] = handlerName;
    tags[TAG_EVENT_TYPE] = eventType;
    tags[TAG_EVENT_BACKFILL] = NONE;
    return tags;
}

isolated function bytesTransferredTags(EventContext context) returns map<string> {
    map<string> tags = destinationTags(context);
    tags[TAG_DIRECTION] = DIRECTION_INBOUND;
    return tags;
}

isolated function databindingTags(EventContext context, string handlerName, string errorType) returns map<string> {
    map<string> tags = destinationTags(context);
    tags[TAG_HANDLER_NAME] = handlerName;
    tags[TAG_ERROR_TYPE] = errorType;
    return tags;
}

isolated function destinationTags(EventContext context) returns map<string> => {
    [TAG_MODULE]: MODULE_HUBSPOT_TRIGGER,
    [TAG_PROTOCOL]: PROTOCOL_HTTP_WEBHOOK,
    [TAG_TYPE]: TYPE_LISTENER,
    [TAG_SERVER_ADDRESS]: context.serverAddress,
    [TAG_SERVER_PORT]: context.serverPort,
    [TAG_DESTINATION_TEMPLATE]: context.template,
    [TAG_DESTINATION_KIND]: DESTINATION_KIND_ENDPOINT
};

// Tags for the runtime's own metrics of the request. No `host` tag: reading the host name needs Java interop.
isolated function runtimeContextTags(EventContext context) returns map<string> => {
    [TAG_MODULE]: MODULE_HUBSPOT_TRIGGER,
    [TAG_PROTOCOL]: PROTOCOL_HTTP_WEBHOOK,
    [TAG_TYPE]: TYPE_LISTENER,
    [TAG_DESTINATION_TEMPLATE]: context.template
};

// Measured before the signature check reads the body, and only when observability is enabled
isolated function observedBodySize(http:Request request) returns int? {
    if !observe:isMetricsEnabled() && !observe:isTracingEnabled() {
        return ();
    }
    int?|error size = trap bodySize(request);
    return size is int ? size : ();
}

isolated function bodySize(http:Request request) returns int? {
    string|error contentLength = request.getHeader("Content-Length");
    if contentLength is string {
        int|error length = int:fromString(contentLength.trim());
        if length is int && length >= 0 {
            return length;
        }
    }
    byte[]|error body = request.getBinaryPayload();
    return body is byte[] ? body.length() : ();
}

isolated function observeRequestArrived(EventContext context, int? size, int? batchSize = ()) {
    if observe:isMetricsEnabled() {
        foreach [string, string] [key, value] in runtimeContextTags(context).entries() {
            logFailure("runtime metric tag", trap observe:addTagToMetrics(key, value));
        }
        if size is int && size > 0 {
            logFailure("bytes transferred metric", trap incrementCounter(METRIC_EVENT_BYTES_TRANSFERRED,
                    METRIC_EVENT_BYTES_TRANSFERRED_DESC, bytesTransferredTags(context), size));
        }
    }
    if observe:isTracingEnabled() {
        foreach [string, string] [key, value] in runtimeContextTags(context).entries() {
            logFailure("span tag", trap observe:addTagToSpan(key, value));
        }
        if batchSize is int {
            logFailure("span tag", trap observe:addTagToSpan(TAG_EVENT_BATCH_SIZE, batchSize.toString()));
        }
    }
}

// The body of a request that fails the check is not trusted, so the request counts as one event
isolated function observeRequestRejected(EventContext context, int? size, error verifyError, error? ackResult) {
    observeRequestArrived(context, size);
    observeRequest(context, OUTCOME_SKIPPED, rejectionReason(verifyError), http:STATUS_UNAUTHORIZED, ackResult);
}

// A signed request whose body is not an array of events counts as one event. The HTTP module answers it with 500.
isolated function observeRequestInvalid(EventContext context, int? size) {
    observeRequestArrived(context, size);
    observeRequest(context, OUTCOME_SKIPPED, REASON_VALIDATION_FAILED, http:STATUS_INTERNAL_SERVER_ERROR, ());
}

isolated function observeRequest(EventContext context, string outcome, string reason, int statusCode,
        error? ackResult) {
    countEvents(context, STAGE_RECEIVED, outcome, reason, NONE, NONE, 1);
    if ackResult is error {
        countEvents(context, STAGE_SETTLED, OUTCOME_RELEASED, REASON_ACK_FAILED, NONE, NONE, 1);
    } else {
        countEvents(context, STAGE_SETTLED, settledOutcome(statusCode), NONE, NONE, NONE, 1);
    }
}

// The dispatcher acknowledges the whole batch before it dispatches any event, so every event settles here
isolated function observeBatchSettled(EventContext context, json[] events, error? ackResult) {
    if !observe:isMetricsEnabled() {
        return;
    }
    map<int>|error countsByType = trap eventCountsByType(events);
    if countsByType is error {
        logFailure("event stage metric", countsByType);
        return;
    }
    foreach [string, int] [eventType, count] in countsByType.entries() {
        if ackResult is error {
            // HubSpot got no answer, so it will send the batch again
            countEvents(context, STAGE_SETTLED, OUTCOME_RELEASED, REASON_ACK_FAILED, NONE, eventType, count);
            countEvents(context, STAGE_RECEIVED, OUTCOME_SKIPPED, REASON_ACK_FAILED, NONE, eventType, count);
        } else {
            countEvents(context, STAGE_SETTLED, OUTCOME_ACCEPTED, NONE, NONE, eventType, count);
        }
    }
}

isolated function eventCountsByType(json[] events) returns map<int> {
    map<int> counts = {};
    foreach json event in events {
        string eventType = eventTypeOf(event);
        counts[eventType] = (counts[eventType] ?: 0) + 1;
    }
    return counts;
}

isolated function observeReceived(EventContext context, string outcome, string reason, string handlerName,
        string eventType) {
    countEvents(context, STAGE_RECEIVED, outcome, reason, handlerName, eventType, 1);
}

isolated function observeDataBinding(EventContext context, string handlerName, decimal startedAt,
        any|error bindResult) {
    if !observe:isMetricsEnabled() {
        return;
    }
    decimal elapsed = time:monotonicNow() - startedAt;
    string errorType = bindResult is error ? errorTypeName(bindResult) : NONE;
    logFailure("databinding duration metric", trap setGauge(METRIC_DATABINDING_DURATION,
            METRIC_DATABINDING_DURATION_DESC, databindingTags(context, handlerName, errorType), <float>elapsed));
}

isolated function countEvents(EventContext context, string stage, string outcome, string reason,
        string handlerName, string eventType, int count) {
    if !observe:isMetricsEnabled() || count <= 0 {
        return;
    }
    logFailure("event stage metric", trap incrementCounter(METRIC_EVENTS, METRIC_EVENTS_DESC,
            eventTotalTags(context, stage, outcome, reason, handlerName, eventType), count));
}

isolated function logFailure(string what, error? result) {
    if result is error {
        log:printDebug("Failed to report the HubSpot trigger " + what, 'error = result);
    }
}

isolated function incrementCounter(string name, string description, map<string> tags, int amount) {
    observe:Counter counter = new (name, description, tags);
    // Returns the counter already registered under the same name and tags, if any
    error? registered = counter.register();
    if registered is () {
        counter.increment(amount);
    }
}

isolated function setGauge(string name, string description, map<string> tags, float value) {
    observe:Gauge gauge = new (name, description, tags, DURATION_STATISTICS);
    error? registered = gauge.register();
    if registered is () {
        gauge.setValue(value);
    }
}
