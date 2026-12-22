# Planned Services

Design notes recovered from `9bf5788`, where they lived as
`services/fake-crm/README.md` and `services/token-breadcrumbs/README.md`. They
are here rather than under `services/` because `services/<name>/` holds config
overlays for services that actually exist in the catalog, and a design-only
directory there looks like a half-built service.

These are **Phase 1 and Phase 2** of [roadmap.md](roadmap.md), and together
they are the difference between a pile of honeypots and something that behaves
like a company.

---

## Fake CRM

An intentionally exposed application that simulates a real small-company SaaS
surface while staying isolated and disposable.

Planned traits:

- Login page and API routes
- Synthetic customers and invoices
- Application logs with request IDs
- Safe, instrumented vulnerability toggles
- Honey credential breadcrumbs

### Why this is the highest-value thing left

The current services are bait with no story: a scanner finds Apache 2.4.49,
exploits a known CVE, and that is the whole interaction. Nothing about it says
anything about who was attacked or what they lost.

A CRM with synthetic customers and invoices changes the question from "was
there an exploit" to "what did they reach, and whose data was it". That is what
detections key on in a real environment, and it is what makes the
lateral-movement chain legible:

```
exposed CRM -> app compromise -> credential discovery in the app's config
            -> internal enumeration -> data tier -> fake customer records
```

Each arrow is a detection opportunity. Right now most of them do not exist
because there is nothing on the other end.

### Design constraints

- Structured application logs — the detection rules want fields, not prose.
  Write JSON with a request ID, and declare the log file in the catalog so it
  gets a CloudWatch log group. A service that logs only to stdout is invisible
  to CloudWatch (see [architecture.md](architecture.md)).
- Vulnerability toggles must be explicit and documented in the catalog's
  `weakness` block, the same way the existing services are. A flaw nobody wrote
  down is a flaw nobody can detect against.
- Synthetic data must be obviously synthetic on inspection, so that if it ever
  leaks nobody mistakes it for real customer data.

---

## Token Breadcrumbs

Honey credentials and tokens, placed where an attacker who has compromised a
service will find them.

Rules, unchanged from the original:

- Never use real credentials.
- Tokens should be scoped to synthetic resources only.
- Every use should be high-signal telemetry.
- Rotate/destroy tokens through Terraform where possible.

### Why they are worth building

A honey token is the cheapest high-fidelity detection there is. Nothing
legitimate ever uses it, so there is no baseline to tune and no false positive
to explain — a single use is a confirmed compromise.

They also close a gap the current lab has: everything detectable today happens
either at the edge (Apache) or in the account (CloudTrail), with nothing in
between. A canary IAM key dropped in the CRM's config file bridges exactly that
gap. An attacker who finds it and calls `sts:GetCallerIdentity` produces a
CloudTrail event that proves the chain from web compromise to cloud access —
which is the single most valuable detection this lab could demonstrate and
currently cannot.

### Implementation sketch

- A canary IAM user with a policy that permits nothing but its own
  `GetCallerIdentity`, created in the `platform` layer so it survives honeynet
  teardown.
- Its access key written into the fake CRM's config by the honeynet layer's
  user-data, so it appears to be a real application credential.
- A detection rule on any use of that principal, severity critical, zero
  tolerance for false positives.
- The existing `cloudtrail_*` rules already cover what an attacker does *after*
  picking it up.

This is a small amount of Terraform and one rule, and it would be the best
return on effort left on the roadmap.
