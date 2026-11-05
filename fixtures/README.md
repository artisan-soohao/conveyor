# Fixtures

`sample-ticket.json` stands in for a real Jira ticket during M1 validation, so
the first several runs of `/conveyor:run` never touch real Jira state (no
transition, no label, no comment on anything real) and never claim a real
worktree-pool slot.

## Using it

```bash
bin/conveyor-launch.sh --repo <throwaway-clone> --fixture fixtures/sample-ticket.json
```

`<throwaway-clone>` should be a disposable git clone — **not** a real
worktree-pool slot, and not a checkout anything else depends on — since M1
may write source, write tests, and commit locally to it.

The fixture's acceptance criteria assume the target repo has something
resembling a `Product` model with a `sku` attribute. If your throwaway clone
doesn't, either point it at a clone of `book-capital-e-commerce-system`, or
edit `sample-ticket.json`'s `description` to describe a trivial, testable
change that actually fits the repo you're using — the shape of the fixture
(`key`, `summary`, `description` with clear given/then acceptance criteria,
`labels`, `blocked_by`, `parent_key`, `story_points`) matters more than its
specific content, since `conveyor-classify` reads rendered ticket text, not
these field names directly.

## When `--fixture` is passed

`/conveyor:run` skips every tracker capability (`tracker.search/get/
transition/comment/label`) entirely — it renders the fixture's fields as the
ticket text handed to `conveyor-classify`, and any tracker write that would
normally happen (claim transition, labels, the amended progress comment, the
ops-ticket report) is logged to the journal and printed instead of actually
called. This is what makes fixture runs safe to repeat freely while the loop
itself is still being trusted.
