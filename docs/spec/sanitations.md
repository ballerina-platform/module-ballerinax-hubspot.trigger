_Author_:  Dinuka Wickramasinghe \
_Created_: 2026-08-24 \
_Updated_: 2026-08-25 \
_Edition_: Swan Lake

# Sanitation for AsyncAPI specification

This document records the sanitation done on top of the AsyncAPI specification for the HubSpot trigger (`asyncapi.yaml`, this directory). Unlike a client connector, this package is a webhook *trigger* (an inbound listener) generated from an AsyncAPI spec, not an OpenAPI client spec — the spec describes the webhook events HubSpot delivers, not a REST API this package calls out to. These changes are done in order to improve the overall usability, and as workarounds for some known language limitations.

1. Added an `x-ballerina-auth` block. The spec previously had no webhook signature verification at all — any POST claiming to be from HubSpot was dispatched unchecked. HubSpot's real v3 scheme was confirmed empirically against a captured live webhook delivery: HMAC-SHA256 of `method + callbackUrl + body + timestamp`, base64-encoded, checked against the `X-HubSpot-Signature-v3` header, with a 5-minute freshness window against the `X-HubSpot-Request-Timestamp` header.
2. Wrapped every message's `payload` as `type: array` with an `items` schema, instead of a bare `$ref`. HubSpot delivers multiple events in a single POST as a JSON array (up to 100 per request) rather than one event per request; the generator detects this batched delivery shape directly from the array-typed payload schema (`ballerina-platform/asyncapi-tools#9058`) and dispatches each array element independently. Without it, the dispatcher would only ever process the first event in each batch.
3. Documented (as a comment block in `asyncapi.yaml`) that `callbackUrl` must exactly match HubSpot's full external request URI — it's part of the signed payload (`$config('callbackUrl')` above), so any mismatch (trailing slash, scheme, path) makes every signature verification fail. Rechecked live on 2026-10-30 against three target URLs: HubSpot signs the URL exactly as entered (`https://host` is signed without a slash although the request arrives at `/`; a path and a query string are signed as they are), so `callbackUrl` stays the full URL rather than a base URL plus the request path.

## Ballerina trigger generation

The Ballerina trigger source (`listener.bal`, `dispatcher_service.bal`, `service_types.bal`, `types.bal`) is generated from `asyncapi.yaml` using the `asyncapi-tools` generator (`ballerina-platform/asyncapi-tools`). The command should be executed from the repository root directory.

```bash
bal asyncapi docs/spec/asyncapi.yaml --protocol http --with-tests -o ballerina/ --force
```

This overwrites `listener.bal`, `dispatcher_service.bal`, `service_types.bal`, and the data-types file in `ballerina/` with fresh output. Diff the result before committing - anything currently correct only because of a hand patch to these files (rather than to the spec or the generator itself) will be silently reverted by this command.

## Observability (hand-written; keep when regenerating)

The event-integration metrics live in the hand-written `ballerina/observability.bal`. Carry these calls over when the trigger is regenerated:

- `listener.bal`: `init` resolves the listener's bind address and port (`resolveListenerEndpoint`), and `attach` passes them and the attach path to the `DispatcherService` constructor.
- `dispatcher_service.bal`, `post .`: measures the body before the signature check (`observedBodySize`), counts a rejected request after the 401 (`observeRequestRejected`), reads the body without `check` so that a body that is not an array of events is counted (`observeRequestInvalid`), and counts the arrival and the acknowledgement of the batch and tags the request's span with its size (`observeRequestArrived`, `observeBatchSettled`).
- `dispatcher_service.bal`, `dispatchBatchedEvents` and `executeRemoteFunc`: count each event as received (`observeReceived`) and time the payload binding (`observeDataBinding`). The binding is no longer `check`ed, so that a failure is counted before it is returned.
