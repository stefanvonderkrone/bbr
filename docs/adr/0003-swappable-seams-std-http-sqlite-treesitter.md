# External dependencies sit behind swappable seams

The HTTP client, the pending-review store, and the syntax highlighter each use a narrow
interface. The interfaces use the same vtable-erasure form as `std.mem.Allocator`.
The interfaces are `HttpClient`, `PendingReviewStore`, and `Highlighter`.

## Why

- `std.http.Client` loads standard proxy environment variables. It sends CONNECT and Basic proxy
  authentication without a C dependency. But Zig 0.16 never starts TLS to the origin inside a
  CONNECT tunnel, and after a refused CONNECT it sends the request to the proxy in plain text.
- The representative corporate environment needs no proxy, proxy authentication, or TLS
  interception. A live `StdHttpClient` check reached Bitbucket Cloud through direct HTTPS.
  A libcurl adapter would add a C dependency without meeting a measured requirement.
- `std.http.Client` does not support proxy bypass lists, NTLM, or Kerberos. A future measured
  requirement for one of these features can replace `StdHttpClient` behind `HttpClient`.
- The Candidate Session live gate passed with two active requests. `HttpClient` therefore permits
  concurrent `send` calls up to the caller's fixed bound. One `StdHttpClient` owns the shared
  connection pool for the TUI lifetime.
- Every seam has a **fake implementation** (canned JSON, in-memory store, no-op highlighter),
  which is what makes the domain logic — diff parsing, thread building, submission ordering,
  failure handling — testable with no network, no disk, and no C toolchain. This is the
  backbone of the TDD approach.

## Consequences

`StdHttpClient` is the only production `HttpClient` adapter. It rejects invalid or unsupported
proxy configuration before a request and never retries through a direct connection.
It fails with `InsecureProxy` before it connects when a proxy is set for an `https` request or for a
Credential request. So with Zig 0.16, bbr reaches Bitbucket Cloud only through a direct connection.

Remote Candidate Session acquisition uses at most two active requests. This limit is not
configurable. Every started request completes before the adapter or branch-owned data is destroyed.

Remote File Enrichment fetches its old and new sides concurrently. Each File uses at most two
requests. LocalReview File Enrichment stays sequential. Both started sides finish before the worker
returns a result. Session Epoch checks reject a result from an old Session.

Callers depend on each interface by value. Production chooses each implementation at its
construction site. `HttpClient` remains the replacement boundary for a future measured need.
