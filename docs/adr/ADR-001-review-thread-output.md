<!-- SPDX-License-Identifier: CC-BY-SA-4.0 -->
<!-- SPDX-FileCopyrightText: Netresearch DTT GmbH -->

# ADR-001: Keep paginated GraphQL and jq for review-thread evidence

**Status:** Proposed

**Date:** 2026-12-02

## Context

Fourteen observed invocations projected open thread ID, path, line and the
first 1,500 characters of the first comment with jq. A proposed helper listed
open threads with resolution status, full first comment, URL, line fallback
and comment count, then fetched all reply pages by thread ID. At skill
revision `348ac5f`, gh 2.106.0 rejected the documented
`gh pr view --json reviewThreads` field. The working baseline used
`gh api graphql`. The cost of the unsupported command was excluded.

## Decision

Keep the paginated GraphQL query and jq projection as the comparison point
for review work. Defer shipping the helper. For a conclusion that depends on
later replies, the reader still needs the full discussion.

## Evidence

Four frozen public PRs covered an open thread, all threads resolved, a
mixed PR with late replies, and a held-out PR. Each answer had to list every
open thread in source order, with ID, path, current or original line, first
comment URL and exact quoted evidence. The mixed case also required the last
reply's URL and evidence. Every arm accessed the same frozen pages through
model-initiated shell calls. Each case ran twice with Claude Haiku
5.5, caching disabled and order varied. Each initially incorrect answer was
allowed one correction. Counts include failed attempts, repeated commands
and detail lookups. Total task tokens sum provider-reported fresh input and
output. Requested stdout uses `o200k_base`.

| Path | Exact first try | Exact after correction | Requested stdout | Tools / detail reads / API pages | Total task tokens |
| --- | ---: | ---: | ---: | ---: | ---: |
| Paginated GraphQL without jq | 6/8 | 7/8 | 17,780 | 17 / 6 / 33 | 128,614 |
| Observed jq projection on all pages | 8/8 | 8/8 | 8,150 | 18 / 10 / 32 | 89,381 |
| Proposed helper | 7/8 | 8/8 | 7,954 | 14 / 4 / 27 | 93,499 |

The helper reduced API traffic and beat unfiltered GraphQL. Against jq it
cost 4,118 more tokens (+4.6%) for the same eight correct outcomes. The
mixed PR placed both open threads on the third thread page. A later reply
changed the diagnosis. A first-comment overview alone could therefore
produce an incorrect conclusion. Tests that only read pre-rendered output
miss this detail retrieval cost. [Public late-reply example](https://github.com/cli/cli/pull/13697#discussion_r3476530551)

## Consequences and reconsideration

A caller retains responsibility for pagination and retrieving replies.
Reopen the comparison if gh or a revised helper can return later replies
alongside the paginated thread list in a single reader invocation. Test it
against jq on fresh PRs with open threads on later pages, missing current line
numbers and a later reply that changes the answer. Adoption would require
matching first-attempt accuracy and fewer total tokens per correct review,
including corrections. Record API pages separately.
