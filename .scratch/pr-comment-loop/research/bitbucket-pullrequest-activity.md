# What the Bitbucket Cloud PullRequest activity API returns

Research date: 2026-12-08

This note answers one question: can the PullRequest activity API replace part of the saved snapshot that `--since` compares?
Ticket 05 (`.scratch/pr-comment-loop/issues/05-pullrequest-snapshot-delta.md`) lists the change kinds that `--since` must report.

The note covers two endpoints:

- `GET /2.0/repositories/{workspace}/{repo_slug}/pullrequests/{pull_request_id}/activity`
- `GET /2.0/repositories/{workspace}/{repo_slug}/pullrequests/activity`

I did not call a live Bitbucket endpoint. I did not use credentials.
Each claim has one of these evidence marks:

- **documented**: the text of the REST reference, the intro pages, or the support pages says it.
- **spec**: the OpenAPI file says it.
- **community**: a Jira BCLOUD issue, a community thread, or a third-party client shows it. This evidence is secondary.
- **documented by absence**: no documented source mentions it. A live probe can confirm it, except for the points that a probe cannot settle.

## Sources

| Short name | URL |
| --- | --- |
| REST reference | https://developer.atlassian.com/cloud/bitbucket/rest/api-group-pullrequests/ |
| OpenAPI spec | https://dac-static.atlassian.com/cloud/bitbucket/swagger.v3.json (downloaded 2026-12-08, `info.version` is `2.0`) |
| REST intro | https://developer.atlassian.com/cloud/bitbucket/rest/intro/ |
| Changelog | https://developer.atlassian.com/cloud/bitbucket/changelog/ |
| Rate limits | https://support.atlassian.com/bitbucket-cloud/docs/api-request-limits/ |
| Webhook payloads | https://support.atlassian.com/bitbucket-cloud/docs/event-payloads/ |
| Legacy 2.0 doc | https://confluence.atlassian.com/bitbucket/pullrequests-resource-423626332.html |
| Jira BCLOUD | https://jira.atlassian.com/browse/BCLOUD-NNNNN, with the key in each row |

## Answer table

| Change kind | In public activity API | Entry key and fields | Evidence |
| --- | --- | --- | --- |
| New Comment | yes | `comment`: `id`, `created_on`, `updated_on`, `content.raw`, `user`, `inline`, `deleted` | documented (REST reference example) |
| New Reply, with parent id | yes, but `parent` is undocumented today | `comment.parent.id` | community (legacy 2.0 doc example), spec has `parent` on `comment` only |
| Edited Comment, old text | no | no edit entry. Only `comment.updated_on` can change. | documented by absence. Live probe needed. |
| Deleted Comment | undocumented | `comment.deleted` exists in the example. No delete entry is documented. | documented (field), undocumented (event) |
| Thread resolved or reopened | undocumented | No activity entry is documented. `comment.resolution` is on the Comment schema. | spec (field). Live probe needed. |
| PullRequest state change | yes | `update.state`, `update.date`, `update.author`, `update.reason` | documented (OPEN, MERGED, DECLINED). SUPERSEDED is in the spec only. |
| New SourceCommit | yes, as the head only | `update.source.commit.hash` | documented (field), community (one commit per push, BCLOUD-24309) |
| Approval | yes | `approval.date`, `approval.user` | documented |
| Removed approval | no | The earlier `approval` entry disappears. No unapprove entry. | community (BCLOUD-24018) |
| Request changes | yes | `changes_requested.date`, `changes_requested.user` | documented (text says "request changes"). Key name is community. |
| Removed request changes | undocumented | none known | documented by absence. Live probe needed. |
| Task created, resolved, deleted | no | Only the internal endpoint has Tasks. | documented (REST reference) and community (BCLOUD-23906) |
| Time filter (`q`, `since`) | no | none | community (BCLOUD-21067, Won't Fix) |

## Endpoint facts

### Description and schema

The REST reference uses one description for both endpoints:

> This handler serves both a v20 and internal endpoint. The v20 endpoint returns reviewer comments, updates, approvals and request changes. The internal endpoint includes those plus tasks and attachments.

Source: REST reference, section "List a pull request activity log". **documented**

The spec has no response schema for either endpoint.
The `200` response has only the text "The pull request activity log". It has no `content` and no `$ref`. **spec**
So the entry shapes come only from the three examples in the description: comment, update, and approval. **spec**
The spec defines no query parameters for either endpoint. It defines only the path parameters. **spec**
Both endpoints need the OAuth scope `pullrequest` or the token scope `read:pullrequest:bitbucket`. **documented**, REST reference.

### Entry envelope

Each element of `values` has an event key and a `pull_request` object. One entry can hold more than one event key.
The `pull_request` object has `type`, `id`, `links`, and `title`. **documented**, REST reference examples.
The repository endpoint returns entries for all PullRequests of the repository. The `pull_request.id` tells them apart. **community**, legacy 2.0 doc.
No example shows an entry id. So a client cannot point to one entry. **documented** by absence.

Third-party clients model four keys: `comment`, `update`, `approval`, and `changes_requested`. **community**:

- https://docs.rs/bitbucket-cli/latest/bitbucket_cli/models/pr/struct.PrActivity.html
- https://github.com/0pilatos0/bitbucket-cli/blob/main/tests/commands/pr.test.ts

One test in the second client has `changes_requested` and `update` in the same entry. **community**
So a parser must accept more than one key in one entry. It must also skip unknown keys.
A Jira DVCS bug shows a parser that failed on `changes_requested`. Source: https://jira.atlassian.com/browse/JSWSERVER-20932. **community**

## Change kinds

### 1. New Comment and new Reply

The `comment` entry holds a `pullrequest_comment` object. **documented**
The example has `id`, `created_on`, `updated_on`, `content.raw`, `content.markup`, `content.html`, `user`, `deleted`, `inline`, `links`, and `type`. **documented**
The example has no `parent` field and no `resolution` field. **documented** by absence.

The spec `comment` schema has `parent` as a `$ref` to `comment`. **spec**
The legacy 2.0 doc shows an activity `comment` with `parent.id` and `parent.links`. **community**, legacy 2.0 doc. That page describes an old API shape.
So the parent id is likely present for a Reply. A live probe must confirm it.

Inline fields can be empty in activity entries.
BCLOUD-21336 reports empty `inline` data. The workaround is `fields=+values.comment.inline.*`. **community**, https://jira.atlassian.com/browse/BCLOUD-21336 (Won't Fix).

### 2. Edited Comment

No source documents an edit entry. **documented** by absence.
The activity API gives no old text. The only edit signal is `comment.updated_on`. **documented**, field in the example.
It is unknown if the activity entry holds the current text or the text at creation time. A live probe must settle it.

Webhooks have `pullrequest:comment_updated`. **documented**, Webhook payloads.
So Bitbucket knows about edits. No source documents an edit entry in the activity API.

### 3. Deleted Comment

The example has `comment.deleted`. **documented**
No source documents a delete entry. **documented** by absence.
It is unknown if a deleted Comment stays in the activity list with `deleted: true`, or disappears. A live probe must settle it.

Webhooks have `pullrequest:comment_deleted`. **documented**, Webhook payloads.
The changelog entry of 7 December 2026 adds fields to the Forge events for created and deleted Comments. That entry does not change the REST activity API. **documented**, Changelog.

### 4. Thread resolved or reopened

No source documents a resolve entry or a reopen entry in the activity API. **documented** by absence.
The spec `pullrequest_comment` schema has `resolution` with `type`, `user`, and `created_on`. **spec**
The REST reference documents `POST` and `DELETE` on `.../comments/{comment_id}/resolve`. **documented**
Webhooks have `pullrequest:comment_resolved` and `pullrequest:comment_reopened`. **documented**, Webhook payloads.
It is unknown if the activity `comment` object carries `resolution`. A live probe must settle it.
A reopen removes the resolution. If the activity Comment carries `resolution`, a reopen shows only as a missing `resolution` on the current state.

### 5. PullRequest state change

The `update` entry has these fields in the example: `description`, `title`, `destination`, `reason`, `source`, `state`, `author`, `date`. **documented**
The text says: "Updates include a state property of OPEN, MERGED, or DECLINED." **documented**
The spec `pullrequest.state` enum also has `SUPERSEDED`. **spec**
The activity text does not mention `SUPERSEDED`. A live probe cannot easily create one.

The legacy 2.0 doc shows `status: "open"` and `user` in place of `state` and `author`. **community**, legacy 2.0 doc. That shape is old.

Each `update` entry is a full copy of the PullRequest fields at that time. No example has an old value and a new value. **documented**
A community thread reports a `changes` object in `update` entries, with `old` and `new` values for `title` and `reviewers`. The same thread reports wrong values in it on the repository endpoint. **community**, https://community.atlassian.com/forums/discussion/3251595/pull-request-activity-log-attributes-changes-to-wrong-pr
A client must not trust `update.changes`. It must compare `update.state` between entries.

### 6. New commits on the source Branch

Each `update` entry has `source.commit.hash` and `source.branch.name`. **documented**
BCLOUD-24309 says each update records only the newest commit of the source Branch at that moment. Earlier commits of the same push are not in the activity API. **community**, https://jira.atlassian.com/browse/BCLOUD-24309
For `--since`, this is enough. The snapshot needs only the current SourceCommit.

BCLOUD-23902 says a destination Branch change has no own entry. The creation entry then shows the new destination. **community**, https://jira.atlassian.com/browse/BCLOUD-23902
BCLOUD-16137 reports `update` entries with null commits after a rebase. **community**, https://jira.atlassian.com/browse/BCLOUD-16137 (Timed out).

### 7. Approval and request changes

The `approval` entry has `date`, `user`, and `pullrequest`. **documented**
The text names "request changes" as an entry kind. It gives no example. **documented**
The key is `changes_requested` with `user` and `date`. One client test also has `reason`. **community**:

- Atlassian staff answer: https://community.atlassian.com/forums/discussion/2761868/to-capture-the-of-requested-changes-each-pr-gets-per-developer
- https://github.com/0pilatos0/bitbucket-cli/blob/main/tests/commands/pr.test.ts

An unapprove removes the earlier `approval` entry. Bitbucket records no unapprove entry. **community**, https://jira.atlassian.com/browse/BCLOUD-24018
No source says what a removed request changes does to the list. A live probe must settle it.
Webhooks have `pullrequest:unapproved` and `pullrequest:changes_request_removed`. **documented**, Webhook payloads. The activity API does not mirror them.

So the activity API cannot report a removed approval. It is unknown for a removed request for changes.
The PullRequest `participants[].state` field is the current Reviewer Verdict. Its values are `approved`, `changes_requested`, or null. **spec**, `participant` schema.

### 8. Tasks

The public v20 endpoint does not return Tasks. Only the internal endpoint does. **documented**, REST reference description.
No page documents the internal URL, its auth, or its stability. **documented** by absence.
BCLOUD-23906 asks for Task events in the public activity API. Its state is "Gathering Interest". **community**, https://jira.atlassian.com/browse/BCLOUD-23906

The public Tasks endpoint is documented: `GET .../pullrequests/{pull_request_id}/tasks`. **documented**, REST reference.
It supports `q`, `sort`, and `pagelen`. **documented**
A Task has `id`, `created_on`, `updated_on`, `state`, `content`, `creator`, `resolved_on`, and `resolved_by`. **spec**, `task` schema.
That endpoint gives the current Tasks only. A deleted Task is absent. So `--since` must compare Task lists to find a deleted Task.

### 9. Ordering, pagination, timestamps, and filters

Ordering is not documented. **documented** by absence.
BCLOUD-19645 fixed out-of-order entries in the UI activity list. It does not say the API order. **community**, https://jira.atlassian.com/browse/BCLOUD-19645

Pagination follows the global rule. A client must follow the opaque `next` link. **documented**, REST intro, section "Pagination".
The global `pagelen` range is 10 to 100. An endpoint can set a different default. **documented**, REST intro.
The activity `next` link carries a `ctx` cursor. A `page` parameter breaks the cursor. **community**, https://jira.atlassian.com/browse/BCLOUD-20376 (Won't Fix).
So `size` and `page` are not reliable on this endpoint. The `next` link is the only contract.

Timestamps per entry kind:

| Entry key | Timestamp field | Evidence |
| --- | --- | --- |
| `comment` | `created_on`, `updated_on` | documented |
| `update` | `date` | documented |
| `approval` | `date` | documented |
| `changes_requested` | `date` | community |

No source documents a `q` or `sort` parameter for the activity API. BCLOUD-21067 asks for a time filter and is closed as Won't Fix. **community**, https://jira.atlassian.com/browse/BCLOUD-21067
The spec lists no `q`, `sort`, or `since` parameter for the endpoints. **spec**
So a client must read pages until it passes its last check time. That rule works only if the order is newest first.

The `fields` parameter works on this endpoint. **community**, BCLOUD-21336 workaround. The REST intro documents `fields` globally. **documented**

### 10. Known gaps and bugs

| Gap | Evidence |
| --- | --- |
| Activity omits entries that the UI shows, after request changes and then approval | community, https://jira.atlassian.com/browse/BCLOUD-23773 (Gathering Impact) |
| Activity sometimes omits approvals | community, https://jira.atlassian.com/browse/BCLOUD-20237 (Timed out) |
| Unapprove deletes the approval entry and adds no entry | community, https://jira.atlassian.com/browse/BCLOUD-24018 |
| One SourceCommit per push only | community, https://jira.atlassian.com/browse/BCLOUD-24309 |
| Destination Branch change has no entry and rewrites the creation entry | community, https://jira.atlassian.com/browse/BCLOUD-23902 |
| Empty `inline` data unless `fields` asks for it | community, https://jira.atlassian.com/browse/BCLOUD-21336 |
| No `q` filter | community, https://jira.atlassian.com/browse/BCLOUD-21067 |
| `page` parameter breaks pagination | community, https://jira.atlassian.com/browse/BCLOUD-20376 |
| `update.changes` has wrong values on the repository endpoint | community, see the community thread link in section 5 |
| No Task entries in v20 | documented, REST reference |
| No response schema in the spec | spec |

Rate limits: `/2.0/repositories/*` calls count against 1,000 requests each hour per user. Scaled limits go up to 10,000. **documented**, Rate limits.
The same page says that limits and page sizes "are subject to change". **documented**
No source states a retention period for activity entries. **documented** by absence.
Entries can still change after the fact. Unapprove deletes an entry, and a destination change rewrites one. **community**

## Can a live probe settle the open points

Yes, for most points. A probe needs a test PullRequest with a script of actions. The user decides about a probe later.

Request:

```text
GET https://api.bitbucket.org/2.0/repositories/demo/sample/pullrequests/42/activity?pagelen=50&fields=%2Bvalues.comment.inline.*,%2Bvalues.comment.resolution,%2Bvalues.comment.parent
```

Also read the same PullRequest through the Comments endpoint and the PullRequest endpoint. Compare the three results.

Actions on the test PullRequest, with a read after each action:

1. Add a root Comment and a Reply. Look at `comment.parent.id` on the Reply entry.
2. Edit the root Comment. Look for a new entry. Compare `comment.content.raw` and `comment.updated_on` with the earlier read.
3. Resolve the Thread, then reopen it. Look for a new entry. Look for `comment.resolution` on the root Comment entry.
4. Delete the Reply. Look if the entry stays with `deleted: true` or disappears.
5. Approve, then unapprove. Confirm that the `approval` entry disappears.
6. Request changes, then remove the request. Look at the `changes_requested` entry and its fields, such as `reason`.
7. Push two commits in one push. Look at `update.source.commit.hash` and the count of new `update` entries.
8. Decline the PullRequest. Look at `update.state` and `update.reason`.
9. Create and resolve a Task. Confirm that no Task entry appears.

Fields to record for each entry: the set of top-level keys, the timestamp field, and the position in `values`.
Also record `next`, `size`, and `page` on each page. This shows the order and the cursor format.

A probe cannot settle these points:

- the retention of old entries
- the missing entries of BCLOUD-23773 and BCLOUD-20237, because they are intermittent
- `SUPERSEDED`, because a probe cannot easily create that state
- the stability of the internal endpoint

## Consequence for `--since`

The activity API can replace a small part of the saved snapshot. It cannot replace the snapshot.

It can replace or support these parts:

- **New root Comments and new Replies.** The `comment` entry has `id` and `created_on`. The parent id needs a probe.
- **SourceCommit change.** The newest `update` entry has `source.commit.hash`. This only matches the current head of the PullRequest.
- **PullRequest state change.** The newest `update` entry has `state`. `SUPERSEDED` is not confirmed.
- **New approvals and new requests for changes.** The `approval` and `changes_requested` entries have a `date`.

It cannot replace these parts:

- **Edited Comments.** No source documents an edit entry, and the API gives no old text. A probe must confirm the entry. Only the saved raw body gives the old text.
- **Deleted Comments.** No delete entry is documented. A probe must show if `deleted: true` stays visible.
- **Resolved or reopened Threads.** No entry is documented. A reopen shows only as a missing `resolution`, if the activity Comment carries it. A probe must confirm. Only the saved resolved state is sure.
- **ScopeState changes.** The activity API has no outdated or orphaned event.
- **Removed Reviewer Verdicts.** Unapprove deletes the earlier entry. A removed request has no known entry. Only the saved `participants[].state` can show it.
- **Tasks.** The v20 endpoint has no Tasks. The internal endpoint is undocumented. Only the saved Task list can show a deleted Task or a changed Task.

Other limits apply to all parts:

- The endpoint has no time filter. A client must read pages and stop by date. That needs a known order.
- Entries can be missing, removed, or rewritten. So the activity API cannot prove that nothing changed.
- An entry has no id. So a client cannot store a cursor to the last entry that it saw.

Recommendation: keep the full saved snapshot as the source of truth for `--since`.
The activity API can add actor and time data to a change that the snapshot comparison found.
Do not use the activity API alone to decide that a PullRequest has no changes.
