# Retrospective

What the author set out to do here, what happened, and what would be done differently. It covers this repository and
[`db-lab`](https://github.com/nikmar0808/db-lab), from 9 October to 4 November 2026, and the event-streaming work
in this repository from 24 November to 1 December 2026 and the Kubernetes work from 1 to 7 December 2026, which have
sections of their own at the end.

## The goal

To bring an enterprise integration background of about 20 years, last hands-on with code around 2013, up to date with how
backends are built and tested today. The method was a series of working proofs of concept, using only free-tier tools.
The code and the documents behind each step were produced with AI assistance. The author ran every step, read every
result, and took the decisions. None of this has run in production.

## What went well

- **The gates found real faults, including in code that nobody had just changed.** A blocking Schemathesis run found that
  an empty string passed as a missing voltage, on a pull request that had not caused it. A nightly scan found two fixable
  vulnerabilities on an unchanged branch.
- **Deliberate failures proved the gates.** Each gate was shown blocking a pull request with a planted fault, so its
  green result means something.
- **A recorded baseline made refactoring safe,** before any test suite existed.
- **Building one feature several ways made the differences visible:** the same task in plain JDBC, `JdbcClient`, JPA and a
  database function, and the same audit record in PostgreSQL and MongoDB, with measured results.
- **Pre-checking each document's code on the real machine, before the steps were written,** cut the corrections found
  during a run from 28 and 13 in the last two stages without it to between zero and three in each stage with it.

## What did not go well

- **Time.** Later POC 2 stages took up to twice their estimate. One 4-hour stage took a full day.
- **Understanding lagged behind execution in the early testing stages.** Following exact steps produced a green build
  faster than it produced the ability to design such a suite from nothing. Later documents were rewritten to teach one idea
  at a time, starting from what the author had actually used before.
- **A dependency bot looks at one package at a time.** Its first run opened eight pull requests, four of which could not
  pass. Rules were needed for major versions and for packages that must move together.
- **Windows surprises cost hours:** `localhost` against `127.0.0.1` took one test run from under a second to ten minutes,
  and a file saved as UTF-16 silently disabled a `.gitignore`.

## What would be done differently

- Start with the data layer's design: a migration tool from the first day, `timestamptz`, and uniqueness rules. Fixing
  them later needed conversions and a short outage.
- Write the idempotency rule into the first contract. A client's retry is normal, not an edge case.
- Teach before executing, and pre-check before writing, from the first stage.

## Event streaming, 24 November to 1 December 2026

Kafka was added to the working backend without changing its REST contracts or its existing tests: an outbox with
two event types, Debezium, two consumers in two languages, one of them also a producer, and end-to-end tests through
the whole chain.

**What went well**

- **Designing around two business shapes, not around the tools.** Halfway through, the plan was reshaped around one
  producer with several events and parties, and a consumer that becomes a producer, told through an asset-replacement
  process the author knew from work and asset management. The tools then each had a clear place.
- **Real Kafka and PostgreSQL in every consumer's tests,** in throwaway containers, on the desktop and in CI alike.
- **Pre-checks kept finding real problems before the steps were written:** Spring for Apache Kafka 4 names its
  dead-letter topic `<topic>-dlt` by default, not the `<topic>.DLT` the system creates, and `docker compose start`
  re-runs a service's one-shot jobs.
- **The stages took less time than planned,** so the work finished well before the planned date, the opposite of the
  earlier work.

**What did not go well**

- **A desktop stack that has run for days hides what a fresh one shows.** CI's first run of the event-chain tests
  failed: on a fresh stack, a stopped consumer's waiting event sat in a partition it had never read, and the lag
  report could not see it. Kafka's own command-line tool has the same blind spot. The report was fixed to count
  every partition of the group's topics.
- **Pinning a library for a security fix creates a dependency of its own.** Libraries pinned above what the Kafka
  client asks for needed Dependabot rules, so that updates stay within what the client was tested with.
- **The optional MongoDB sink connector was set aside** to keep the finish date.

**What would be done differently**

- Run each end-to-end check once on a stack started from empty volumes, as CI does, before trusting a result from a
  long-lived one.

## Kubernetes, 1 to 7 December 2026

The same backend, unchanged in its code, was moved onto a local Kubernetes cluster beside Compose: plain manifests
first, then one Helm chart; Kafka on the Strimzi operator; Prometheus and Grafana with a lag dashboard and two alerts;
failure drills with a runbook; and the chart installed into a throwaway cluster in CI on every pull request.

**What went well**

- **Plain manifests before the chart.** Writing each Deployment, StatefulSet and Job by hand first made the chart a
  packaging step, not a new subject; the chart then reproduced them exactly.
- **Breaking things on purpose taught more than building them.** Nine drills, two of them blind, produced every
  failure message the runbook now quotes. A blind round nearly missed a service scaled to zero, which shows only as an
  absence; the health check was sharpened to compare replica counts with the chart.
- **CI proved what the laptop never had.** The laptop's release was taken over from objects first applied with
  kubectl; only the CI job installs into an empty cluster, and it passed on its first run.
- **Measuring before deciding.** A probe of GitHub's runner (memory, disk, timings) settled that the whole stack fits
  a free standard runner, so no paid runner was needed.

**What did not go well**

- **Memory.** The cluster takes 5.1 to 5.7 GiB, and Windows about 5.7 GB of a 16 GB laptop. With an editor and its
  language extensions open the machine paged. The working rule became: start the cluster only for the steps that need
  it, stop it afterwards, and keep Grafana scaled down.
- **The documents overstated the required checks.** They said thirteen checks were required on `develop` and `main`;
  the rulesets, edited by hand, held nine: the four checks added with the event consumers were never put into them, so
  they could have failed without blocking a merge. The list is
  now kept as code (`scripts/set-required-checks.ps1`) and both rulesets were made to match it.
- **A fifth image went unscanned.** The Kafka Connect image was built and run in the cluster and in CI but appeared in
  none of the scans. Its first scan found 42 fixable findings, all in the vendor's base image; removing unused parts
  and updating the operating system cleared 25, and the rest are accepted with an expiry date. The same lesson as in
  the event-streaming work: a list of images exists in several files, and a new one must be added to each.
- **Pre-checks of CI changes on throwaway branches left runs visible in this public repository.** They now run in a
  separate scratch repository that is deleted afterwards.

**What would be done differently**

- Add every new image to every scan, and every new CI job to the rulesets, in the same pull request that creates it.
- Size the laptop's work for its memory from the first day: decide which components run together before building them.

## What remains

The limitations are listed in the [README](../README.md#known-limitations). The next steps are practice at designing test
suites without a guide, an upgrade of the gateway to Spring Boot 4, an upgrade of Strimzi
that clears the Connect image's accepted findings, the same stack on AWS, and experience on real projects.