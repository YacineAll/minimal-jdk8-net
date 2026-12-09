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
| 4 | `utils/Utils.java` | `getPayloadMergeStage` → recursive deep merge (`$mergeObjects` is shallow) + `$literal` | Medium |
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

## 4. `Utils.getPayloadMergeStage(dateCondition, payload)`

### Current code

```java
public static Document getPayloadMergeStage(Document dateCondition, Document payload) {
    return new Document(PAYLOAD,
        new Document(COND_MONGO_KEY, Arrays.asList(
            dateCondition,
            new Document("$mergeObjects", Arrays.asList("$payload", payload)),  // newer event: new values win
            new Document("$mergeObjects", Arrays.asList(payload, "$payload"))   // older event: existing values win, new fills gaps
        )));
}
```

### Why it breaks with a nested payload

**`$mergeObjects` is shallow.** It only merges **top-level keys**.

- With the flat payload, every leaf was a top-level key (`"a/b/c"`), so this was effectively a **merge per leaf**. That's why the payload was flattened.
- With a nested payload, `businessPaymentInformation` (and every other top-level object) is **replaced as a whole**:
  - newer event: any sub-field that exists only in the stored document is **lost**
  - older event: the existing sub-object wins entirely, so the older event **no longer fills missing sub-fields**

There's also an existing bug: `payload` is passed **without `$literal`**, so values starting with `$` are read as field paths and keys starting with `$` are read as operators.

### Option A: full replace (simplest)

Use this only if you accept that an **older** event no longer fills gaps:

```java
public static Document getPayloadMergeStage(Document dateCondition, Document payload) {
    return new Document(PAYLOAD, new Document(COND_MONGO_KEY, Arrays.asList(
            dateCondition,
            new Document("$literal", payload), // newer → take new payload as-is
            "$" + PAYLOAD                      // older → keep existing
    )));
}
```

### Option B (recommended): recursive deep merge, the same behaviour as the flat version

This builds one nested `$mergeObjects` per sub-object, so the merge still happens **per leaf**, exactly like the flat keys did. Arrays and scalars are leaves, which matches `KEEP_ARRAYS`.

```java
public static Document getPayloadMergeStage(Document dateCondition, Document payload) {
    Document safePayload = payload == null ? new Document() : payload;
    return new Document(PAYLOAD, new Document(COND_MONGO_KEY, Arrays.asList(
            dateCondition,
            deepMerge(PAYLOAD, safePayload, true),   // newer event: new leaves win
            deepMerge(PAYLOAD, safePayload, false)   // older event: existing leaves win, new fills gaps
    )));
}

/**
 * Recursive $mergeObjects. Sub-documents are merged key by key; arrays and scalars are leaves.
 * Keys of the stored document that are absent from the event are kept.
 */
private static Document deepMerge(String path, Document incoming, boolean incomingWins) {
    String existing = "$" + path;

    // stored value at 'path' if it is an object, else {} (avoids "$mergeObjects requires object inputs")
    Document existingOrEmpty = new Document(COND_MONGO_KEY, Arrays.asList(
            new Document("$eq", Arrays.asList(new Document("$type", existing), "object")),
            existing,
            new Document()));

    Document fields = new Document();
    for (Map.Entry<String, Object> entry : incoming.entrySet()) {
        String key = entry.getKey();
        if (key.startsWith("$") || key.contains(".")) {
            throw new IllegalArgumentException("Unsupported payload key: " + path + "." + key);
        }
        String childPath = path + "." + key;
        Object value = entry.getValue();

        if (value instanceof Document child && !child.isEmpty()) {
            fields.append(key, deepMerge(childPath, child, incomingWins));            // recurse
        } else if (incomingWins && !(value instanceof Document)) {
            fields.append(key, new Document("$literal", value));                      // new leaf wins
        } else {
            // older event, or empty {} in the event: keep existing, else take new
            fields.append(key, new Document("$ifNull",
                    Arrays.asList("$" + childPath, new Document("$literal", value))));
        }
    }

    if (fields.isEmpty()) {
        return existingOrEmpty;
    }
    return new Document("$mergeObjects", Arrays.asList(existingOrEmpty, fields));
}
```

Imports needed: `java.util.Map`.

**Notes on Option B**
- The keys of `fields` are plain field names, and their values are expressions, so `$literal` only wraps the **leaves**.
- Keys containing `.` or starting with `$` are invalid in an expression object, so the method throws. The exception goes to `errorHandler`; decide whether that event should go to the DLQ.
- An empty `{}` in the event keeps the existing sub-object instead of wiping it. (The flat version would have overwritten it with `{}`.)
- **Type conflicts:** if the stored value at a path is a scalar or an array and the event has an object there, the guard treats the old value as `{}`, so the new object wins. If the stored value is an **array of objects**, `"$payload.a.b"` resolves to an array of values. Avoid payload schemas where the same path is sometimes an array and sometimes an object.
- The generated pipeline is roughly 2 × (number of leaves) in size. That's fine for ISO 20022 payloads, but don't log it at debug level in production.

### Also
- `getProcessingDateMergeStage` and `getLocalBusinessTimeMergeStage` are **unchanged**. They work on top-level fields, not on `payload`.
- Use `"$" + PAYLOAD` instead of the hard-coded `"$payload"` string.
- The rest of `UpsertEventPipelineBuilder.build()` stays as it is: `ids`, `direction`, `lastEvent`, the recovery fields, `$set` and `getFilter(...)`.
- Regenerate the fixtures `src/test/resources/*/expected-query-result/pipeline-stage-1.json` and `pipeline-stage-2.json`. The generated pipeline shape changes completely.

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
