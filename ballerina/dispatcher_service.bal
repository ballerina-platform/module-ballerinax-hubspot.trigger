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
import ballerina/log;
import ballerina/time;
import ballerinax/asyncapi.native.handler;

service class DispatcherService {
    *http:Service;
    private map<GenericServiceType> services = {};
    private handler:NativeHandler nativeHandler = new ();
    private string? webhookSecret;
    private string callbackUrl;
    private final readonly & EventContext eventContext;

    isolated function init(string? webhookSecret, string callbackUrl, ListenerEndpoint eventEndpoint, string basePath) {
        self.webhookSecret = webhookSecret;
        self.callbackUrl = callbackUrl;
        self.eventContext = eventContext(eventEndpoint, basePath);
    }

    isolated function addServiceRef(string serviceType, GenericServiceType genericService) returns error? {
        if (self.services.hasKey(serviceType)) {
            return error(string `Service of type ${serviceType} has already been attached`);
        }
        self.services[serviceType] = genericService;
    }

    isolated function removeServiceRef(string serviceType) returns error? {
        if (!self.services.hasKey(serviceType)) {
            return error(string `Cannot detach the service of type ${serviceType}. Service has not been attached to the listener before`);
        }
        _ = self.services.remove(serviceType);
    }

    resource function post .(http:Caller caller, http:Request request) returns error? {
        int? bodySize = observedBodySize(request);
        error? verifyResult = self.verifyWebhookSignature(request, self.webhookSecret);
        if verifyResult is error {
            string reason = verifyResult.message().startsWith("Unauthorized:") ? verifyResult.message() : "Unauthorized: Malformed Request";
            log:printWarn("WEBHOOK_SIGNATURE_REJECTED", reason = reason, path = request.rawPath);
            http:Response r = new;
            r.statusCode = http:STATUS_UNAUTHORIZED;
            error? ackResult = caller->respond(r);
            observeRequestRejected(self.eventContext, bodySize, verifyResult, ackResult);
            check ackResult;
            return;
        }
        json|error payload = request.getJsonPayload();
        json[]|error eventsArray = payload is json ? payload.ensureType() : payload;
        if eventsArray is error {
            observeRequestInvalid(self.eventContext, bodySize);
            return eventsArray;
        }
        observeRequestArrived(self.eventContext, bodySize, eventsArray.length());
        http:Response ackResponse = new;
        ackResponse.statusCode = http:STATUS_OK;
        error? ackResult = caller->respond(ackResponse);
        observeBatchSettled(self.eventContext, eventsArray, ackResult);
        check ackResult;
        _ = start self.dispatchBatchedEvents(eventsArray, "");
    }

    isolated function dispatchBatchedEvents(json[] eventsArray, string eventType) returns error? {
        foreach json event in eventsArray {
            json|error eventTypeField = event.subscriptionType;
            if eventTypeField is error {
                observeReceived(self.eventContext, OUTCOME_SKIPPED, REASON_VALIDATION_FAILED, NONE, NONE);
                log:printError("DISPATCH_FAILED", eventTypeField);
                continue;
            }
            string elementEventType = eventTypeField.toString();
            boolean|error dispatchResult = self.matchRemoteFunc(event, elementEventType);
            if dispatchResult is error {
                log:printError("DISPATCH_FAILED", dispatchResult);
            } else if !dispatchResult {
                observeReceived(self.eventContext, OUTCOME_SKIPPED, REASON_NO_HANDLER_MATCHED, NONE, eventTypeOf(event));
                log:printWarn("NO_HANDLER_FOR_EVENT", eventIdentifier = elementEventType);
            }
        }
    }

    private isolated function verifyWebhookSignature(http:Request request, string? webhookSecret) returns error? {
        if webhookSecret is () || webhookSecret.trim() == "" {
            return error("Unauthorized: Webhook Secret Not Configured");
        }
        if !request.hasHeader("X-HubSpot-Request-Timestamp") {
            return error("Unauthorized: Missing Freshness Header");
        }
        string freshnessHeaderValue = check request.getHeader("X-HubSpot-Request-Timestamp");
        decimal freshnessTimestamp;
        do {
            freshnessTimestamp = check decimal:fromString(freshnessHeaderValue);
        } on fail {
            return error("Unauthorized: Invalid Freshness Header");
        }
        decimal freshnessNowMillis = <decimal>time:utcNow()[0] * 1000;
        decimal freshnessSkewMillis = freshnessNowMillis - freshnessTimestamp;
        if freshnessSkewMillis.abs() > 300000d {
            return error("Unauthorized: Request Timestamp Expired");
        }
        if !request.hasHeader("X-HubSpot-Signature-v3") {
            return error("Unauthorized: Missing Signature Header");
        }
        string receivedHeader = check request.getHeader("X-HubSpot-Signature-v3");
        map<string> extractedHeaderValues = {};
        int headerCursor = 0;
        extractedHeaderValues["signature"] = receivedHeader.substring(headerCursor);
        headerCursor = receivedHeader.length();
        if !extractedHeaderValues.hasKey("signature") {
            return error("Unauthorized: Missing Header Component: signature");
        }
        string payloadToHash = string `${request.method}${self.callbackUrl}${check request.getTextPayload()}${check request.getHeader("X-HubSpot-Request-Timestamp")}`;
        byte[] computedDigest = check crypto:hmacSha256(payloadToHash.toBytes(), webhookSecret.toBytes());
        string computedSignature = computedDigest.toBase64();
        string expectedHeader = string `${computedSignature}`;
        if !crypto:equalConstantTime(receivedHeader.toBytes(), expectedHeader.toBytes()) {
            return error("Unauthorized: Signature Mismatch");
        }
    }

    private isolated function matchRemoteFunc(json payload, string eventType) returns boolean|error {
        if check self.matchRemoteFuncForCompany(payload) {
            return true;
        }
        if check self.matchRemoteFuncForContact(payload) {
            return true;
        }
        if check self.matchRemoteFuncForConversation(payload) {
            return true;
        }
        if check self.matchRemoteFuncForDeal(payload) {
            return true;
        }
        if check self.matchRemoteFuncForTicket(payload) {
            return true;
        }
        if check self.matchRemoteFuncForProduct(payload) {
            return true;
        }
        if check self.matchRemoteFuncForLineItem(payload) {
            return true;
        }
        return false;
    }

    private isolated function matchRemoteFuncForCompany(json payload) returns boolean|error {
        match payload.subscriptionType {
            "company.creation" => {
                check self.executeRemoteFunc(payload, "company.creation", "CompanyService", "onCompanyCreation");
                return true;
            }
            "company.deletion" => {
                check self.executeRemoteFunc(payload, "company.deletion", "CompanyService", "onCompanyDeletion");
                return true;
            }
            "company.propertyChange" => {
                check self.executeRemoteFunc(payload, "company.propertyChange", "CompanyService", "onCompanyPropertyChange");
                return true;
            }
            "company.associationChange" => {
                check self.executeRemoteFunc(payload, "company.associationChange", "CompanyService", "onCompanyAssociationChange");
                return true;
            }
            "company.merge" => {
                check self.executeRemoteFunc(payload, "company.merge", "CompanyService", "onCompanyMerge");
                return true;
            }
            "company.restore" => {
                check self.executeRemoteFunc(payload, "company.restore", "CompanyService", "onCompanyRestore");
                return true;
            }
        }
        return false;
    }

    private isolated function matchRemoteFuncForContact(json payload) returns boolean|error {
        match payload.subscriptionType {
            "contact.creation" => {
                check self.executeRemoteFunc(payload, "contact.creation", "ContactService", "onContactCreation");
                return true;
            }
            "contact.deletion" => {
                check self.executeRemoteFunc(payload, "contact.deletion", "ContactService", "onContactDeletion");
                return true;
            }
            "contact.propertyChange" => {
                check self.executeRemoteFunc(payload, "contact.propertyChange", "ContactService", "onContactPropertyChange");
                return true;
            }
            "contact.associationChange" => {
                check self.executeRemoteFunc(payload, "contact.associationChange", "ContactService", "onContactAssociationChange");
                return true;
            }
            "contact.merge" => {
                check self.executeRemoteFunc(payload, "contact.merge", "ContactService", "onContactMerge");
                return true;
            }
            "contact.restore" => {
                check self.executeRemoteFunc(payload, "contact.restore", "ContactService", "onContactRestore");
                return true;
            }
            "contact.privacyDeletion" => {
                check self.executeRemoteFunc(payload, "contact.privacyDeletion", "ContactService", "onContactPrivacyDeletion");
                return true;
            }
        }
        return false;
    }

    private isolated function matchRemoteFuncForConversation(json payload) returns boolean|error {
        match payload.subscriptionType {
            "conversation.creation" => {
                check self.executeRemoteFunc(payload, "conversation.creation", "ConversationService", "onConversationCreation");
                return true;
            }
            "conversation.deletion" => {
                check self.executeRemoteFunc(payload, "conversation.deletion", "ConversationService", "onConversationDeletion");
                return true;
            }
            "conversation.propertyChange" => {
                check self.executeRemoteFunc(payload, "conversation.propertyChange", "ConversationService", "onConversationPropertyChange");
                return true;
            }
            "conversation.privacyDeletion" => {
                check self.executeRemoteFunc(payload, "conversation.privacyDeletion", "ConversationService", "onConversationPrivacyDeletion");
                return true;
            }
            "conversation.newMessage" => {
                check self.executeRemoteFunc(payload, "conversation.newMessage", "ConversationService", "onConversationNewMessage");
                return true;
            }
        }
        return false;
    }

    private isolated function matchRemoteFuncForDeal(json payload) returns boolean|error {
        match payload.subscriptionType {
            "deal.creation" => {
                check self.executeRemoteFunc(payload, "deal.creation", "DealService", "onDealCreation");
                return true;
            }
            "deal.deletion" => {
                check self.executeRemoteFunc(payload, "deal.deletion", "DealService", "onDealDeletion");
                return true;
            }
            "deal.propertyChange" => {
                check self.executeRemoteFunc(payload, "deal.propertyChange", "DealService", "onDealPropertyChange");
                return true;
            }
            "deal.associationChange" => {
                check self.executeRemoteFunc(payload, "deal.associationChange", "DealService", "onDealAssociationChange");
                return true;
            }
            "deal.merge" => {
                check self.executeRemoteFunc(payload, "deal.merge", "DealService", "onDealMerge");
                return true;
            }
            "deal.restore" => {
                check self.executeRemoteFunc(payload, "deal.restore", "DealService", "onDealRestore");
                return true;
            }
        }
        return false;
    }

    private isolated function matchRemoteFuncForTicket(json payload) returns boolean|error {
        match payload.subscriptionType {
            "ticket.creation" => {
                check self.executeRemoteFunc(payload, "ticket.creation", "TicketService", "onTicketCreation");
                return true;
            }
            "ticket.deletion" => {
                check self.executeRemoteFunc(payload, "ticket.deletion", "TicketService", "onTicketDeletion");
                return true;
            }
            "ticket.propertyChange" => {
                check self.executeRemoteFunc(payload, "ticket.propertyChange", "TicketService", "onTicketPropertyChange");
                return true;
            }
            "ticket.associationChange" => {
                check self.executeRemoteFunc(payload, "ticket.associationChange", "TicketService", "onTicketAssociationChange");
                return true;
            }
            "ticket.merge" => {
                check self.executeRemoteFunc(payload, "ticket.merge", "TicketService", "onTicketMerge");
                return true;
            }
            "ticket.restore" => {
                check self.executeRemoteFunc(payload, "ticket.restore", "TicketService", "onTicketRestore");
                return true;
            }
        }
        return false;
    }

    private isolated function matchRemoteFuncForProduct(json payload) returns boolean|error {
        match payload.subscriptionType {
            "product.creation" => {
                check self.executeRemoteFunc(payload, "product.creation", "ProductService", "onProductCreation");
                return true;
            }
            "product.deletion" => {
                check self.executeRemoteFunc(payload, "product.deletion", "ProductService", "onProductDeletion");
                return true;
            }
            "product.propertyChange" => {
                check self.executeRemoteFunc(payload, "product.propertyChange", "ProductService", "onProductPropertyChange");
                return true;
            }
            "product.merge" => {
                check self.executeRemoteFunc(payload, "product.merge", "ProductService", "onProductMerge");
                return true;
            }
            "product.restore" => {
                check self.executeRemoteFunc(payload, "product.restore", "ProductService", "onProductRestore");
                return true;
            }
        }
        return false;
    }

    private isolated function matchRemoteFuncForLineItem(json payload) returns boolean|error {
        match payload.subscriptionType {
            "line_item.creation" => {
                check self.executeRemoteFunc(payload, "line_item.creation", "LineItemService", "onLineItemCreation");
                return true;
            }
            "line_item.deletion" => {
                check self.executeRemoteFunc(payload, "line_item.deletion", "LineItemService", "onLineItemDeletion");
                return true;
            }
            "line_item.propertyChange" => {
                check self.executeRemoteFunc(payload, "line_item.propertyChange", "LineItemService", "onLineItemPropertyChange");
                return true;
            }
            "line_item.associationChange" => {
                check self.executeRemoteFunc(payload, "line_item.associationChange", "LineItemService", "onLineItemAssociationChange");
                return true;
            }
            "line_item.merge" => {
                check self.executeRemoteFunc(payload, "line_item.merge", "LineItemService", "onLineItemMerge");
                return true;
            }
            "line_item.restore" => {
                check self.executeRemoteFunc(payload, "line_item.restore", "LineItemService", "onLineItemRestore");
                return true;
            }
        }
        return false;
    }

    private isolated function executeRemoteFunc(json payload, string eventName, string serviceTypeStr, string eventFunction) returns error? {
        GenericServiceType? genericService = self.services[serviceTypeStr];
        if genericService is GenericServiceType {
            service object {} serviceObj = genericService;
            decimal bindingStartedAt = time:monotonicNow();
            any|error boundEvent = self.nativeHandler.bindEventPayload(serviceObj, eventFunction, payload);
            observeDataBinding(self.eventContext, eventFunction, bindingStartedAt, boundEvent);
            if boundEvent is error {
                observeReceived(self.eventContext, OUTCOME_SKIPPED, REASON_VALIDATION_FAILED, eventFunction, subscriptionEventType(eventName));
                return boundEvent;
            }
            observeReceived(self.eventContext, OUTCOME_SUCCESS, NONE, eventFunction, subscriptionEventType(eventName));
            check self.nativeHandler.invokeRemoteFunction(boundEvent, eventName, eventFunction, serviceObj);
        } else {
            observeReceived(self.eventContext, OUTCOME_SKIPPED, REASON_NO_HANDLER_MATCHED, NONE, subscriptionEventType(eventName));
            log:printDebug("SERVICE_NOT_ATTACHED", serviceType = serviceTypeStr, eventName = eventName);
        }
    }
}
