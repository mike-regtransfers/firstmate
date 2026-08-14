---
name: shutdown
description: Run the deliberate clean-shutdown procedure and record it, so the next session can tell an overnight shutdown from a crash. Use when the captain invokes /shutdown or says they are shutting down cleanly, shutting down, finishing for the day, closing down, or that they are off.
user-invocable: true
metadata:
  internal: true
---

# shutdown

The captain's machine goes off overnight.
Before it does they ask for a clean shutdown, and they leave work in a stable state with PRs up.
Nothing used to survive that shutdown to say so, so the next morning an empty session server and a set of dead endpoints looked exactly like a crash.
It got reported as one, with a decision request attached, when the true answer was "this is the normal morning state, here are the PRs waiting for you".
This skill's job is to make the shutdown a recorded fact, and to be honest when it is not clean.

## Run it

```
bin/fm-shutdown.sh
```

It verifies every task in this home from that task's own local copy: nothing uncommitted, nothing unpushed, the branch and commit it is sitting on, the recorded PR and whether the forge says it is open or merged, and the worker's current state.
It then records a verdict per task and one overall verdict.
On a clean verdict it also stops this home's monitoring and hands back the helm, so the next session starts clean.

`bin/fm-shutdown.sh --help` owns the exact mechanics, and `bin/fm-shutdown-lib.sh`'s header owns the record itself: its format, its per-task fingerprint, and the rules that make it stale or superseded.
Read those rather than restating them.

It changes no project and tears nothing down.
Every task, branch, and local copy survives a shutdown untouched, and cleanup stays a separate, later decision.

## Tell the captain the outcome

Clean, exit 0: say how many jobs are stable, name each PR waiting on them with its full `https://...` URL, and say plainly that it is safe to power off.
Keep the machinery out of it, with no watchers, locks, records, or task ids.

Not clean, exit 1: lead with the concrete problem, one line per job, in the captain's nouns.
"The login-fix worker has uncommitted changes", "the export branch has a commit that was never pushed", "the parser worker is still writing".
Then the consequence, that powering off now can lose that work.
Then the options and a recommendation, usually to let a working worker reach a stable point or to land what is finished, and to run the command again afterwards.

Never describe a not-clean shutdown as clean, and never soften it into a routine progress note.
This is the one report where a false reassurance costs the captain real work.

## What you must not do to make it pass

- Do not remove, edit, or rewrite the record to look clean.
  A record that always says clean is worse than no record.
- Do not clean up, tear down, or discard anything to turn a not-clean task into a clean one.
  Teardown is not a shutdown step, and discarding unlanded work needs the captain's explicit word for that exact work.
- Do not run the procedure while another live session owns this home.
  It refuses, and that refusal is correct.

## If work resumes in the same session

A clean shutdown hands back the helm, so this session no longer holds it.
If the captain carries on working instead of powering off, run `bin/fm-session-start.sh` first.
It takes the helm again, reports the record, and retires it, which puts the home back under ordinary supervision.
There is no separate undo.

## The next morning

The session-start digest reports the record when one is present, before the per-task endpoint lines it explains.
Read it as follows:

- Clean and matching: the dead endpoints are expected.
  Relay the stable work and the PRs waiting on the captain, and treat cleanup or resumption as the ordinary next decision rather than as recovery from a crash.
- Stale for a task: that local copy changed after the record was written.
  Believe nothing the record says about that task and reconcile it normally.
- Superseded: work was dispatched after the record.
  It describes nothing current, so ignore it.
- Not clean: the shutdown left the named tasks unsafe.
  Check those first, and say so to the captain rather than opening with the PR list.
- Absent: no clean shutdown was recorded.
  Dead endpoints are unexplained, so treat them as an ordinary unexplained stop and reconcile.

## Scope

The command covers this home only.
Registered secondmates are separate homes with their own work and their own supervision, and this verdict says nothing about them.
If any are registered, tell the captain that their work was not verified here, and offer to ask each one to shut down cleanly through the ordinary routing path before the machine goes off.
