# Store `payload` as a nested object (remove flattening)

**Scope:** `connect` module, package `com.bnpparibas.itg.ps.dhf.pds`
**Assumptions:**
- Every event carries the **full** payload, so the latest event (subject to the date condition) **replaces** `payload` entirely.
- The target is a **new collection**, so there is no data migration and no need to read old flat keys.

---

## Summary of changes

| # | File | Change | Effort |
|---|------|--------|--------|
| 1 | `transform/NestedPayloadFlattener.java` | **New** – no-op flattener (deep copy only) | Small |
| 2 | `strategy/UpsertEventsStrategy.java` | Wire the new flattener (1 line) | Trivial |
| 3 | `event/EventContextBuilder.java` | Work on a payload copy, dotted `pmtIdPath`, stop mutating input | Medium |
| 4 | `pipeline/UpsertEventPipelineBuilder.java` | `getPayloadMergeStage` → single `$cond` + `$literal` | Small |
| 5 | `Utils.java` | `getPayloadFields` → walk nested path (22 callers unchanged) | Small |
| 6 | `UpsertEventPipelineBuilder.getSpecialArraysStage` | ⚠️ Check that the array history isn't wiped | To verify |
| 7 | Cleanup | Delete `JsonPayloadFlattener`, `json-flattener` dependency | Small |
| 8 | Indexes / tests / consumers | Nested dotted paths | Medium |

---

## 1. Create `NestedPayloadFlattener` (new file)

**Why:** keep the `PayloadFlattener` interface so the wiring and the `EventContextBuilder` calls stay unchanged. It returns **deep copies** and skips the `toJson()` → `parse()` round trip, so Long, Decimal128 and Date keep their BSON types.

```java
package com.bnpparibas.itg.ps.dhf.pds.transform;

import com.bnpparibas.itg.ps.dhf.pds.Utils; // adjust to the real package
import org.bson.Document;

import java.util.List;

/**
 * Keeps the payload nested. Only returns defensive deep copies.
 */
public class NestedPayloadFlattener implements PayloadFlattener {

    @Override
    public Document flatten(Document source) {
        return source == null ? new Document() : Utils.deepCopy(source);
    }

    @Override
    public List<Document> flattenNestedDocuments(List<Document> elements) {
        if (elements == null || elements.isEmpty()) {
            return List.of();
        }
        return elements.stream()
                .map(d -> d == null ? new Document() : Utils.deepCopy(d))
                .toList();
    }
}
```

> 💡 The method names now lie ("flatten"). You can rename the interface to `PayloadTransformer` later. For now, keeping the names makes the diff minimal.

---

## 2. `UpsertEventsStrategy` – default constructor (line 32)

**Before**
```java
PayloadFlattener flattener = new JsonPayloadFlattener();
```

**After**
```java
PayloadFlattener flattener = new NestedPayloadFlattener();
```

Nothing else changes in this class. `UpdateManyModel(filter, pipeline, options)` stays the same.

> Optional: if you want to run the old (flat) and new (nested) connectors in parallel, read a connector property (for example `pds.payload.nested=true`) and choose the implementation from it.

---

## 3. `EventContextBuilder.build(Document input)`

### 3.a Work on a **copy** of the payload (fixes a hidden bug)

`payload.getEmbedded(...)` returns a **reference**. So `bpmtId.remove("others")` currently modifies the original `input`, and the raw event stored in `events` (when `KEEP_EVENTS` is on) loses `others` too.

**Before (≈ line 47)**
```java
Document payload = getPayload(input);
```

**After**
```java
Document originalPayload = getPayload(input);
Document payload = originalPayload == null ? new Document() : deepCopy(originalPayload);
```

### 3.b Dotted path for `others`

**Before (≈ lines 52-53)**
```java
String pmtIdJsonObject = type.toLowerCase() + "Ids";
String pmtIdFlatPath = "payload.businessPaymentInformation/pmtId/" + pmtIdJsonObject + "/others";
```

**After**
```java
String pmtIdJsonObject = type.toLowerCase() + "Ids";
String pmtIdPath = "payload.businessPaymentInformation.pmtId." + pmtIdJsonObject + ".others";
```

Then pass `pmtIdPath` to `new SpecialArraysContext(...)` (≈ line 89) and rename the component in `SpecialArraysContext` from `pmtIdFlatPath` to `pmtIdPath` (rename in the IDE to update all usages).

### 3.c `others` removal: unchanged, but now on the copy

```java
Document bpmtId = payload.getEmbedded(
        Arrays.asList(BUSINESS_PAYMENT_INFORMATION, "pmtId", pmtIdJsonObject), new Document());
bpmtId.remove("others"); // OK: 'payload' is now a copy, input is untouched
```

Keep the removal. `others` is managed by the special-arrays stage, not by the payload `$set`.

### 3.d The "flattened" payload and the input copy

**Before (≈ lines 66, 98-99)**
```java
Document flattenedPayload = payloadFlattener.flatten(payload);
...
Document inputWithFlatPayload = deepCopy(input);
inputWithFlatPayload.put(PAYLOAD, flattenedPayload);
```

**After**
```java
Document nestedPayload = payloadFlattener.flatten(payload); // now a deep copy, still nested
...
Document inputWithPayload = deepCopy(input);
inputWithPayload.put(PAYLOAD, nestedPayload);
```

Pass `nestedPayload` and `inputWithPayload` where `flattenedPayload` and `inputWithFlatPayload` were passed to `new EventContext(...)`. Renaming the `EventContext` record components is optional but recommended.

### 3.e Things that do **not** change
- `miscRefs`, `rmtInfStrd`, `pmtIdOthers` and `actnOnPmt` still go through `flattenNestedDocuments(...)`, which now returns nested copies.
- `getRefVals(miscRefs)` reads `e.getString("refVal")`, a top-level key of each element, so it still works.
- `getBeneficiaryIBAN(payload)`, `getOrgnlTxId(input)` and the date/recovery getters already read the raw nested input, so they're unaffected.
- `eventSourceInput = KEEP_EVENTS ? deepCopy(input) : null` now stores the **true original** event, including `others`. That's a behaviour fix; tell the consumers of `events` about it.

---

## 4. `UpsertEventPipelineBuilder.getPayloadMergeStage(...)`

The current implementation (not shown in the screenshots) builds one entry per flat key. Replace it with a **single field** that replaces the whole payload when the event is newer:

```java
private static Document getPayloadMergeStage(Document dateCondition, Document payload) {
    return new Document(PAYLOAD, new Document("$cond", List.of(
            dateCondition,                          // event is newer → take new payload
            new Document("$literal", payload),      // ⚠️ mandatory, see below
            "$" + PAYLOAD                           // event is older → keep existing
    )));
}
```

> ⚠️ **`$literal` is mandatory.** In an update pipeline, a document value is parsed as an *expression*:
> - keys starting with `$` are read as operators, which causes an error or corrupts the data
> - string values starting with `$` (e.g. `"$ABC"`) are read as **field references**
> - an empty sub-document `{}` raises *"an empty object is not a valid value"*
>
> `$literal` stores the value exactly as-is.

The rest of `build()` stays as it is: `mainMergeStage.append(PROCESSING_DATE, ...)`, `ids`, `direction`, `lastEvent`, the recovery fields, `$set` and `getFilter(...)`.

---

## 5. `Utils.getPayloadFields(Document payload, String path)` – 22 usages

Today it does `payload.get(path)` with flat keys like `"businessPaymentInformation/pmtId/x"`. On a nested payload that returns the default value **without any error**. Change only this method so it walks the path. All 22 callers keep their `/` paths.

```java
public static String getPayloadFields(Document payload, String path) {
    if (payload == null || path == null) {
        return DEFAULT_STRING_VALUE;
    }
    Object current = payload;
    for (String key : path.split("/")) {
        if (current instanceof Document doc) {
            current = doc.get(key);
        } else if (current instanceof List<?> list && key.matches("\\d+")) {
            int index = Integer.parseInt(key);           // old MONGODB-mode index, e.g. x/0/y
            current = index < list.size() ? list.get(index) : null;
        } else {
            return DEFAULT_STRING_VALUE;
        }
        if (current == null) {
            return DEFAULT_STRING_VALUE;
        }
    }
    return current instanceof String s ? s : DEFAULT_STRING_VALUE;
    // ↑ keep your existing non-String fallback here if the original method had one
}
```

> Also search for **any other** `.get("...something/...")`, `.containsKey("...")` or loop over `payload.keySet()` that assumes flat keys. In particular, check **`extractSearchableIds(context.payload())`**: if it loops over the keys of the flat document (e.g. keys ending with `Id`), it must be rewritten as a recursive walk.

---

## 6. ⚠️ Verify `getSpecialArraysStage(arrays, searchableIds)`

The pipeline is `[mainStage, specialArraysStage]`, and **stage 2 sees the result of stage 1**.

If the special-arrays stage merges the new arrays with the **existing** ones by reading `"$payload...."` (e.g. `$setUnion` / `$concatArrays` with `"$" + pmtIdPath`), then stage 1 has **already replaced** `payload` and the history is **silently lost**.

**Fix:** save the old arrays first, then replace, then merge, then clean up.

```java
// stage 0: save existing arrays before payload is replaced
Document saveOld = new Document("$set", new Document()
        .append("_old_others", "$" + arrays.pmtIdPath())
        .append("_old_miscRefs", "$payload.<miscRefs path>")
        .append("_old_rmtInfStrd", "$payload.<rmtInfStrd path>")
        .append("_old_actnOnPmt", "$payload.<actnOnPmt path>"));

// in getSpecialArraysStage: read "$_old_xxx" instead of "$payload...."

Document cleanup = new Document("$unset",
        List.of("_old_others", "_old_miscRefs", "_old_rmtInfStrd", "_old_actnOnPmt"));

List<Document> pipeline = List.of(saveOld, mainStage, specialArraysStage, cleanup);
```

Also note: deduplication (`$setUnion`, `$in`) now compares **whole nested documents**, and **field order matters**. `{a:1,b:2}` ≠ `{b:2,a:1}`. If producers may change field order, deduplicate on a key (e.g. `refVal`) instead.

---

## 7. Cleanup

- Delete `JsonPayloadFlattener.java` once nothing references it.
- Remove the `com.github.wnameless.json:json-flattener` dependency from `pom.xml` / `build.gradle`.
- Rename leftovers: `flattenedPayload`, `inputWithFlatPayload`, `pmtIdFlatPath`.

---

## 8. New collection, tests and consumers

**Indexes** (dotted nested paths):
```js
db.<newCollection>.createIndex({ "ids": 1, "type": 1, "direction": 1, "subProduct": 1 }) // filter fields, as today
db.<newCollection>.createIndex({ "payload.businessPaymentInformation.pmtId.<x>": 1 })    // if you query payload fields
```

**Unit tests to update or add**
- [ ] JSON fixtures expecting `"a/b/c"` keys → nested structure
- [ ] `getPayloadFields` with nested paths, missing paths, array index paths, non-string leaves
- [ ] Payload containing a value starting with `$` → stored as-is (`$literal`)
- [ ] Payload containing an empty sub-object `{}` → no error
- [ ] Older event arriving after a newer one → `payload` **not** replaced (date condition)
- [ ] Two events for the same payment → special arrays (`others`, `miscRefs`, …) **accumulated, not lost** (§6)
- [ ] `KEEP_EVENTS=true` → stored raw event still contains `others`
- [ ] Long / Decimal128 / Date fields keep their BSON type in the database

**Consumers** of the new collection (APIs, reports, BI): queries use `payload.a.b.c`, not `payload["a/b/c"]`.

---

## Pay attention checklist

- [ ] `$literal` around the payload in the pipeline
- [ ] Never modify `input`: work on `deepCopy(payload)`
- [ ] `getPayloadFields` and `extractSearchableIds` no longer assume flat keys
- [ ] Special-arrays history survives the payload replacement (stage order)
- [ ] Dedup of nested array elements isn't sensitive to field order
- [ ] Document size ≤ 16 MB, nesting depth ≤ 100 (no longer reduced by flattening)
- [ ] Optional: still consider `UpdateOneModel` instead of `UpdateManyModel` if one event = one payment document
- [ ] Optional: avoid logging the full pipeline at debug level (it contains IBANs and payment data)
