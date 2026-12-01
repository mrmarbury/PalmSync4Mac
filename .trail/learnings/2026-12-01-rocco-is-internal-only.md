# Rocco is internal-only: never reference the sync workflow in public artifacts

Date: 2026-12-01
Touches: PR drafts, AGENTS.md (Rocco Integration section), .trail/learnings, future ADP cycle closes

## Decided
- User (engineer) instructed (2026-12-01, after PR #53 was opened): information
  about the Rocco sync — writebacks, standing gates, vault references, laws
  coverage handoffs — must NEVER appear in public artifacts. Public artifacts
  are PR descriptions, GitHub issues, PR review comments, commit messages that
  land on main, and anything else visible outside the engineer + agent circle.
  Rocco is "only interesting to us".
- Origin: the drafted PR body for #42/#53 contained an "After merge — Rocco
  writeback owed per the standing gate" section. The engineer removed it before
  opening the PR. Agents must not put it (or anything like it) back.

## Watch out
- Where Rocco references ARE fine: docs/contracts/ (local contract files),
  .trail/learnings/, Discord threads with Rocco, and private session notes.
  The tell-rocco skill and the writeback format stay as they are — this rule
  is about outbound public text, not about the channel itself.
- The AGENTS.md Rocco Integration section now carries this rule so future
  sessions inherit it without relearning it.
